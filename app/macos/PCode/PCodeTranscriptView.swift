import AppKit
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

/// The transcript's "New" divider: a hairline across the reading column with a small
/// label at its trailing end, drawn in the gap above the first row the user has not seen.
final class PCodeNewDividerView: NSView {
    static let height: CGFloat = 14
    private static let label = "New"
    private var lineColor: NSColor = .controlAccentColor
    private var backgroundColor: NSColor = .clear

    override var isFlipped: Bool { true }
    // Never in the way of selecting or clicking the rows around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("New messages below")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(theme: PCodeTranscriptTheme) {
        guard lineColor != theme.accent || backgroundColor != theme.background else { return }
        lineColor = theme.accent
        backgroundColor = theme.background
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let text = NSAttributedString(string: Self.label, attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: lineColor,
            .kern: 0.3,
        ])
        let textSize = text.size()
        let midY = (bounds.height / 2).rounded(.down) + 0.5
        let labelWidth = ceil(textSize.width) + 12
        let labelRect = CGRect(x: bounds.maxX - labelWidth, y: 0, width: labelWidth, height: bounds.height)

        lineColor.withAlphaComponent(0.55).setStroke()
        let line = NSBezierPath()
        line.lineWidth = 1
        line.move(to: CGPoint(x: bounds.minX, y: midY))
        line.line(to: CGPoint(x: labelRect.minX, y: midY))
        line.stroke()

        // The label sits in a small capsule at the line's end, clear of the text beside it.
        let capsule = NSBezierPath(roundedRect: labelRect, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        backgroundColor.setFill()
        capsule.fill()
        lineColor.withAlphaComponent(0.16).setFill()
        capsule.fill()
        text.draw(at: CGPoint(
            x: labelRect.midX - textSize.width / 2,
            y: (bounds.height - textSize.height) / 2))
    }
}

/// Weak target proxy so `CADisplayLink` never creates a retain cycle with `PCodeTranscriptDocumentView`.
private final class PCodeDisplayLinkProxy: NSObject {
    weak var target: PCodeTranscriptDocumentView?

    init(target: PCodeTranscriptDocumentView) {
        self.target = target
    }

    @objc func tick(_ sender: CADisplayLink) {
        guard let target else {
            sender.invalidate()
            return
        }
        target.handleDisplayLinkTick(sender)
    }
}

/// Flipped, virtualized AppKit document view supporting responsive scrolling (`prepareContent(in:)`),
/// bare TextKit 2 rendering, rich Markdown blocks, model-owned cross-item selection, and
/// frame-coalesced streaming.
final class PCodeTranscriptDocumentView: NSView, NSUserInterfaceValidations, PCodePathLinkResolving, PCodeTaskLinkResolving, PCodeVirtualizedDocumentView {
    static let horizontalPadding: CGFloat = 24
    /// Reference transcript width the dock and composer cards size against. The reading
    /// column itself follows the font (`columnMetrics(forAvailableWidth:typography:)`).
    static let maxContentWidth: CGFloat = 820
    /// Code columns a wide row (code, table, diff) fits before wrapping or scrolling.
    static let wideCodeColumns: CGFloat = 106
    /// A code card's width beyond its text: insets on both sides plus the line slack.
    static let wideCardChrome: CGFloat = PCodeCodeBlockView.textInsetX * 2 + PCodeCodeBlockView.lineSlack
    /// English-like sample for average advance (letter frequency and spaces of real prose).
    private static let measureSample =
        "When the cache misses, the loader reads the file from disk, parses each record, "
        + "and stores the result so the next request returns quickly."

    /// Horizontal reading column. Rows are `proseWidth` wide and start at `originX`; code
    /// and diffs grow to fit their content up to `wideWidth`, and a table that cannot fit
    /// the prose measure takes all of `wideWidth`. A wider top-level row
    /// shares `originX` unless `minX(forWidth:)` slides it left to stay inside `maxX`;
    /// indented rows keep `originX + indent` and are capped at `maxX` instead.
    struct Column: Equatable {
        let originX: CGFloat
        let proseWidth: CGFloat
        let wideWidth: CGFloat
        /// Right edge rows stay inside: the window less `horizontalPadding`.
        let maxX: CGFloat

        /// Width for a row whose content asks for `natural` points.
        func width(fitting natural: CGFloat) -> CGFloat {
            min(wideWidth, max(proseWidth, natural))
        }

        /// Left edge of a row `width` wide: the column's, unless that would run the row
        /// past `maxX`, in which case it slides left just enough to fit.
        func minX(forWidth width: CGFloat) -> CGFloat {
            max(PCodeTranscriptDocumentView.horizontalPadding, min(originX, maxX - width))
        }
    }

    private static var measureCache: (typography: PCodeTypographySnapshot, prose: CGFloat, wide: CGFloat)?

    /// Unclamped prose and wide measures for `typography`: average advance of real text in
    /// the prose font times `typography.proseWidth` (characters, spaces included), and `wideCodeColumns` of the code-block
    /// font plus card padding (never narrower than prose).
    static func readingMeasures(for typography: PCodeTypographySnapshot) -> (prose: CGFloat, wide: CGFloat) {
        if let cached = measureCache, cached.typography == typography {
            return (cached.prose, cached.wide)
        }
        func averageAdvance(_ font: NSFont) -> CGFloat {
            let width = (measureSample as NSString).size(withAttributes: [.font: font]).width
            return width / CGFloat(measureSample.count)
        }
        let prose = ceil(averageAdvance(typography.proseNSFont()) * CGFloat(typography.proseWidth))
        let codeFont = typography.codeNSFont(scale: typography.codeBlockScale)
        let wide = max(prose, ceil(averageAdvance(codeFont) * wideCodeColumns + wideCardChrome))
        measureCache = (typography, prose, wide)
        return (prose, wide)
    }

    static func columnMetrics(forAvailableWidth availableWidth: CGFloat, typography: PCodeTypographySnapshot) -> Column {
        let measures = readingMeasures(for: typography)
        return columnMetrics(forAvailableWidth: availableWidth, proseMeasure: measures.prose, wideMeasure: measures.wide)
    }

    /// The prose column is centered, so replies and tool cards sit square under the
    /// composer; wider rows share its left edge and grow right (see `Column.minX`). Both
    /// clamp to the window and never start before `horizontalPadding`.
    static func columnMetrics(forAvailableWidth availableWidth: CGFloat, proseMeasure: CGFloat, wideMeasure: CGFloat) -> Column {
        let usable = max(1, availableWidth - horizontalPadding * 2)
        let prose = min(usable, proseMeasure)
        let wide = min(usable, max(prose, wideMeasure))
        let originX = max(horizontalPadding, floor((availableWidth - prose) * 0.5))
        return Column(originX: originX, proseWidth: prose, wideWidth: wide, maxX: horizontalPadding + usable)
    }

    func columnMetrics(forAvailableWidth availableWidth: CGFloat) -> Column {
        Self.columnMetrics(forAvailableWidth: availableWidth, typography: typography)
    }

    /// A top-level prompt drawn as an edge-to-edge band (its text still sits in the column).
    func isFullBleedBand(_ item: PCodeTranscriptItem) -> Bool {
        item.kind == .prompt && promptStyle == .band && item.depth == 0 && item.eventCard == nil
    }

    /// Document-space x and width of `item`'s row view. Mounting, selection and
    /// accessibility frames all go through here so they agree.
    func rowHorizontalSpan(
        for item: PCodeTranscriptItem,
        column: Column,
        availableWidth: CGFloat
    ) -> (x: CGFloat, width: CGFloat) {
        if isFullBleedBand(item) { return (0, availableWidth) }
        let span = columnSpan(for: item, column: column)
        // Collapsible rows hang into the gutter so their chevron sits left of the column and
        // their text keeps the prose's left edge (`PCodeToolRowHeader`).
        guard Self.hangsIntoGutter(item) else { return span }
        let hang = min(PCodeToolRowHeader.hang, max(0, span.x))
        return (span.x - hang, span.width + hang)
    }

    /// Rows whose view starts `PCodeToolRowHeader.hang` points left of the column.
    static func hangsIntoGutter(_ item: PCodeTranscriptItem) -> Bool {
        switch item.kind {
        case .tool, .toolGroup, .diff, .narration: return true
        default: return false
        }
    }

    private func columnSpan(for item: PCodeTranscriptItem, column: Column) -> (x: CGFloat, width: CGFloat) {
        let indent = item.leadingIndent(typography: typography)
        guard item.usesWideMeasure else {
            return (column.originX + indent, max(1, column.proseWidth - indent))
        }
        let width = column.width(fitting: naturalWidth(for: item) + indent)
        if indent > 0 {
            // Nested rows (lists, quotes, sub-agents) keep the column's edge, so their
            // indent and quote bars line up with the prose around them; they scroll instead.
            return (column.originX + indent, max(1, min(width, column.maxX - column.originX) - indent))
        }
        return (column.minX(forWidth: width), width)
    }

    /// Preferred width for a code, table, or diff row (0 when the prose measure will do).
    /// Code and diff rows ask for the width needed to avoid scrolling sideways; tables stay
    /// on the prose measure whenever they can wrap readably and otherwise snap to the wide
    /// measure. Chunks of one long code block share the widest chunk's width.
    func naturalWidth(for item: PCodeTranscriptItem) -> CGFloat {
        if case .diff(_, let isExpanded) = item.payload, !isExpanded { return 0 }
        guard let groupID = item.codeBlockGroupID, let index = itemIndexByID[item.id] else {
            return ownNaturalWidth(for: item)
        }
        var widest = ownNaturalWidth(for: item)
        for step in [-1, 1] {
            var i = index + step
            while items.indices.contains(i), items[i].codeBlockGroupID == groupID {
                widest = max(widest, ownNaturalWidth(for: items[i]))
                i += step
            }
        }
        return widest
    }

    private func ownNaturalWidth(for item: PCodeTranscriptItem) -> CGFloat {
        let measure = naturalMeasure(for: item)
        if let metrics = measure.tableMetrics {
            let measures = Self.readingMeasures(for: typography)
            return PCodeTableBlockView.preferredRowWidth(
                metrics, prose: measures.prose - item.leadingIndent(typography: typography), wide: measures.wide)
        }
        return measure.width
    }

    /// `item`'s natural width (and a table's cell metrics), measured once per revision and
    /// typography snapshot, shared by layout and the row's `configure`, so neither measures it again.
    private func naturalMeasure(for item: PCodeTranscriptItem) -> NaturalMeasure {
        if let cached = naturalWidthCache[item.id],
           cached.revision == item.revision,
           cached.typography == typography {
            return cached.measure
        }
        let measure: NaturalMeasure
        switch item.payload {
        case .codeBlock(_, let code, _, _, _, _):
            measure = NaturalMeasure(width: PCodeCodeBlockView.naturalWidth(code: code, typography: typography))
        case .table(let table):
            let metrics = PCodeTableBlockView.metrics(table: table, typography: typography, theme: theme)
            measure = NaturalMeasure(width: 0, tableMetrics: metrics)
        case .diff(let payload, _):
            let patch = cachedDiffAttributedString(for: item.id, payload: payload).string
            measure = NaturalMeasure(width: PCodeCodeBlockView.naturalWidth(code: patch, typography: typography))
        default:
            measure = NaturalMeasure(width: 0)
        }
        naturalWidthCache[item.id] = (item.revision, typography, measure)
        return measure
    }

    /// Draw quote bars beside a code card split out of a blockquote, aligned with the prose
    /// rows' bars (at the column edge) and bridging the gaps to neighbouring quoted rows.
    private func updateQuoteBars(_ view: PCodeCodeBlockView, at index: Int, frame: CGRect, column: Column) {
        let quoteDepth = items[index].codeBlockMarkdownIndent?.quoteDepth ?? 0
        guard quoteDepth > 0 else {
            view.setQuoteBars(depth: 0, columnOffset: 0, extendAbove: 0, extendBelow: 0)
            return
        }
        let entries = layoutEngine.entries
        func isQuoted(_ i: Int) -> Bool {
            guard items.indices.contains(i), entries.indices.contains(i) else { return false }
            switch items[i].payload {
            case .prose(_, _, _, _, let indent, _): return indent.quoteDepth > 0
            case .codeBlock(_, _, _, _, _, let indent): return indent.quoteDepth > 0
            default: return false
            }
        }
        // Reach across the row gap and the prose row's text inset to its bars.
        let rowInset = PCodeProseRowView.textInsetY
        let gapAbove = isQuoted(index - 1)
            ? max(0, frame.minY - (entries[index - 1].yOffset + entries[index - 1].height)) + rowInset : 0
        let gapBelow = isQuoted(index + 1)
            ? max(0, entries[index + 1].yOffset - frame.maxY) + rowInset : 0
        // Prose rows draw their bars from their text view's edge, inset inside the row.
        let columnEdge = column.originX + CGFloat(items[index].depth) * PCodeTranscriptItem.depthIndent
            + PCodeProseRowView.textInsetX
        view.setQuoteBars(
            depth: quoteDepth,
            columnOffset: frame.minX - columnEdge,
            extendAbove: gapAbove,
            extendBelow: gapBelow)
    }

    /// `rowHorizontalSpan` for the row at `index` at the current width, as `mountViews` places it.
    func rowSpan(at index: Int) -> (x: CGFloat, width: CGFloat) {
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        return rowHorizontalSpan(
            for: items[index],
            column: columnMetrics(forAvailableWidth: availableWidth),
            availableWidth: availableWidth)
    }

    private struct AppliedRowState: Equatable {
        let itemID: String
        let revision: UInt64
        let width: CGFloat
        let appearanceGeneration: UInt64
    }

    /// No `oldValue`, so element edits stay in place.
    private(set) var rawItems: [PCodeTranscriptItem] = [] {
        didSet { rawItemsMutationCount &+= 1 }
    }
    /// Projects only the live turn when the rows before it are untouched.
    private var incrementalProjector = PCodeIncrementalProjector()
    /// Every `rawItems` mutation since the last projection, counted by `didSet`.
    private var rawItemsMutationCount = 0
    /// Mutations announced with `noteRawItemsMutation` since the last projection. When the
    /// two counts disagree some edit went unannounced, so nothing is assumed unchanged.
    private var rawItemsNotedMutationCount = 0
    /// Rows before this index are unchanged since the last projection, if the counts agree.
    private var rawItemsUnchangedPrefix = 0

    /// Call just before mutating `rawItems` at `index` or later (inserting, removing or
    /// replacing), so the next projection can reuse the history before it.
    private func noteRawItemsMutation(from index: Int) {
        rawItemsUnchangedPrefix = min(rawItemsUnchangedPrefix, max(0, index))
        rawItemsNotedMutationCount &+= 1
    }

    /// Diagnostics for tests and benchmarks: how the last projection ran.
    var lastProjectionWasIncremental: Bool { incrementalProjector.lastPath == .incremental }
    var lastProjectedRawRowCount: Int { incrementalProjector.lastProjectedRowCount }

    /// Leading displayed rows already compared equal to the most recent projection, after
    /// spacing normalization and excluding held tickers. Only the diff's own writes announce
    /// their index; direct updates, history replacement and any other edit discard the proof.
    private var matchingDisplayPrefix = 0
    private var nextDiffWriteIndex = 0
    private(set) var lastSkippedDisplayComparisons = 0

    private(set) var items: [PCodeTranscriptItem] = [] {
        // No `oldValue`, so element edits stay in place.
        didSet {
            matchingDisplayPrefix = min(matchingDisplayPrefix, nextDiffWriteIndex)
            nextDiffWriteIndex = 0
            lastMountedState = nil
            if items.isEmpty == reportedHasItems { reportedHasItems.toggle(); onHasItemsChange?(reportedHasItems) }
        }
    }
    /// Whether any row shows, as last reported to `onHasItemsChange`.
    private(set) var reportedHasItems = false
    /// Called when the transcript goes from no rows to some, or back.
    var onHasItemsChange: ((Bool) -> Void)?
    private(set) var layoutEngine = PCodeTranscriptLayoutEngine() {
        didSet { lastMountedState = nil }
    }
    private(set) var stickyBottom = PCodeStickyBottomState()
    private(set) var selection: PCodeTranscriptSelection? {
        didSet {
            // A plain click sets a collapsed selection on mouseDown and clears it
            // on mouseUp; neither changes the selected text, so don't notify.
            let effective = selection.flatMap { $0.isEmpty ? nil : $0 }
            let previous = oldValue.flatMap { $0.isEmpty ? nil : $0 }
            if effective != previous, window != nil {
                NSAccessibility.post(element: self, notification: .selectedTextChanged)
            }
        }
    }
    weak var textFinder: NSTextFinder?
    var cachedSearchIndex: PCodeTranscriptSearchIndex?
    var accessibilityRowProxies: [String: PCodeTranscriptAccessibilityRowElement] = [:]
    /// Called on plain click or non-navigation typing to hand keyboard focus back to the composer.
    var onReturnFocusToComposer: (() -> Void)?
    var onInspectDiff: ((_ callID: String, _ path: String) -> Void)?
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)?
    var webLinks = PCodeWebLinks()
    /// Directories that relative paths written in the transcript resolve against (the
    /// session's working directory); with none, only absolute and `~/` paths become links.
    var pathLinkBaseDirectoriesProvider: (() -> [String])?
    var pathLinkBaseDirectories: [String] { pathLinkBaseDirectoriesProvider?() ?? [] }
    /// Whether a task ID written in the transcript names a task on the session's project
    /// board; with none, task IDs stay plain text.
    var taskLinkExists: ((_ taskID: String) -> Bool)?
    func hasTaskLink(id: String) -> Bool { taskLinkExists?(id) ?? false }
    /// Opens a backlog task's detail sheet for a clicked task ID.
    var onOpenTask: ((_ taskID: String) -> Void)?
    var onOpenEvent: ((_ source: String, _ target: String) -> Void)?
    private var toggledEventIDs: Set<String> = []
    var onInspectAgent: ((_ callID: String) -> Void)?
    var onInspectCommand: ((_ callID: String, _ command: String) -> Void)?
    /// In the `/btw` drawer, `q` hands focus back to the composer without forwarding `q` (`btw_tail`).
    var swallowsQToReturnFocus = false
    /// When `true` (default), consecutive settled tools/edits fold into an expandable summary pill
    /// above any currently running tools.
    var groupTools: Bool = PCodeTranscriptPreferences.shared.groupTools {
        didSet {
            guard groupTools != oldValue else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [],
                foldSnapshot: nil,
                animateShift: true,
                settlePresentationToggle: true,
                bypassCommandSectionHolds: true)
        }
    }
    /// When `true` (opt-in, default off), an assistant message followed by a tool row in the same turn
    /// collapses to one dimmed, two-line `.narration` row that expands in place.
    var demoteNotes: Bool = PCodeTranscriptPreferences.shared.demoteNotes {
        didSet {
            guard demoteNotes != oldValue else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [],
                foldSnapshot: nil,
                animateShift: true,
                settlePresentationToggle: true)
        }
    }
    /// Whether thinking rows show (pcode's `show_thinking`; a live pane follows its host).
    /// Hidden rows stay in `rawItems`, so showing them again needs no replay.
    private var animateShowThinkingChanges = true
    var showThinking: Bool = PCodeThinkingVisibility.loadDefaultFromPreferences() {
        didSet {
            guard showThinking != oldValue else { return }
            syncProjectedItems(
                revealNewIDs: [],
                foldSnapshot: nil,
                animateShift: animateShowThinkingChanges,
                settlePresentationToggle: true,
                inheritSplitWorkGroupOpenState: showThinking && !oldValue)
            onShowThinkingChange?(showThinking)
        }
    }
    /// Told when `showThinking` changes, from any source (host, `/show-thinking`, the toggle).
    var onShowThinkingChange: ((Bool) -> Void)?

    /// Update `showThinking`, optionally without row-shift animation (used when
    /// syncing a newly attached transcript to its host's mode).
    func setShowThinking(_ shown: Bool, animate: Bool) {
        flushPendingProjection()
        guard shown != showThinking else { return }
        let previous = animateShowThinkingChanges
        animateShowThinkingChanges = animate
        defer { animateShowThinkingChanges = previous }
        showThinking = shown
    }
    /// Framing for prompt rows; changing it re-measures, since padding and the `.bar`/`.band` weight differ per style.
    var promptStyle: PCodePromptStyle = PCodeTranscriptPreferences.shared.promptStyle {
        didSet {
            guard promptStyle != oldValue else { return }
            appearanceGeneration &+= 1
            clearAttributedCache()
            if stickyBottom.shouldProgrammaticallyPin {
                settlingAtTrueBottom {
                    layoutEngine.invalidateAllMeasurements()
                    remountVisibleViews()
                }
            } else {
                resetBottomSlack()
                layoutEngine.invalidateAllMeasurements()
                remountVisibleViews()
            }
        }
    }

    var typography: PCodeTypographySnapshot
    var theme: PCodeTranscriptTheme
    var highlighter: any PCodeSyntaxHighlighter

    private var mountedViews: [String: any PCodeTranscriptRowHosting] = [:] {
        didSet { lastMountedState = nil }
    }
    private var appliedStates: [String: AppliedRowState] = [:] {
        didSet { lastMountedState = nil }
    }
    private var rawItemIndexByID: [String: Int] = [:]
    private var itemIndexByID: [String: Int] = [:]
    private var expandedGroupIDs: Set<String> = []
    private var collapsedGroupIDs: Set<String> = []
    var autoExpand = PCodeTranscriptPreferences.shared.autoExpand {
        didSet {
            guard autoExpand != oldValue, groupTools else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [], foldSnapshot: nil, animateShift: false,
                settlePresentationToggle: true, bypassCommandSectionHolds: true)
        }
    }
    /// `.narration` row IDs the user expanded back into the message's own rows.
    private var expandedNoteIDs: Set<String> = []
    /// Each row of a demoted message, mapped to the `.narration` row standing in for it.
    private var narrationIDByRawItemID: [String: String] = [:]
    private var absorbPulseByGroupID: [String: UInt64] = [:]
    /// When each live tool/diff row started showing as active, so its running look can be
    /// held for `minimumRunningLookSeconds`.
    private var activeSinceByRawID: [String: CFTimeInterval] = [:]
    /// Least time a row keeps its running look (spinner, accent, clock) once it shows it. A
    /// call that settles sooner is still drawn as running until this is up, and only then
    /// as settled, so a read that takes 20ms registers as a beat of work instead of a
    /// one-frame flash of colour. Each row times itself from its own start, so a burst
    /// settles as a quick cascade and the transcript never trails the turn by more than this.
    ///
    /// The gate is `upsertItem`, which every live row passes through, so top-level cards,
    /// nested calls and the rows of an expanded group all get it without knowing about it.
    /// It applies to live updates of a transcript on screen: replayed history, and a
    /// document in no window, settle at once. Prose arriving below cuts it short too: a row
    /// settling (and folding) above an answer already on screen would pull the answer up.
    var minimumRunningLookSeconds: CFTimeInterval = 0.6
    private struct DeferredSettle {
        var item: PCodeTranscriptItem
        let token: UInt64
    }
    /// Settled rows still drawn as running, with the row each becomes once its time is up.
    private var deferredSettles: [String: DeferredSettle] = [:]
    private var nextDeferToken: UInt64 = 0
    /// What a sub-agent row's ticker (or a nested group's one-row window) shows, and since
    /// when: it changes at most once per `minimumTickerSeconds`, skipping calls that
    /// came and went meanwhile, rather than rewriting itself for every call.
    /// Longer than the running look: the ticker is the only place these calls are named, and
    /// the next one overwrites it, so each has to stay up long enough to be read.
    var minimumTickerSeconds: CFTimeInterval = 1.2
    private struct TickerDwell {
        var shown: String
        var since: CFTimeInterval
    }
    private var tickerDwellByRowID: [String: TickerDwell] = [:]
    private var tickerRefreshToken: UInt64 = 0
    /// Settled cards still shown on their own below their group, waiting to fold into it
    /// together (`holdOpen`), and when each settled.
    private var heldOpenSince: [String: CFTimeInterval] = [:]
    private var heldOpenIDs: Set<String> { Set(heldOpenSince.keys) }
    /// When the first card of the waiting batch was held, which bounds how long it waits.
    private var heldBatchStartedAt: CFTimeInterval?
    /// The one fold timer still standing; arming another retires it.
    private var heldFoldToken: UInt64 = 0
    private var nextHoldToken: UInt64 = 0
    /// The longest a settled card waits on its own before folding into its group, and (up to
    /// `foldQuietSeconds`) how long the run must go quiet first. `0` folds at once.
    ///
    /// Cards fold as a batch, in one motion: each settle pushes the fold back to
    /// `foldQuietSeconds` after it, but never past this long after the batch's first card,
    /// so a steady stream of calls still folds every few seconds rather than piling up.
    /// A card that settled less than `foldQuietSeconds` before that deadline sits it out and
    /// starts the next batch, so the last calls of a burst are as readable as the first.
    var minimumLiveCardSeconds: CFTimeInterval = 4
    /// How long after its last call settles a run waits before its settled cards fold, and
    /// the least time any one card stays up (unless other rows land below its run, or the
    /// turn ends).
    static let foldQuietSeconds: CFTimeInterval = 2
    private var cardQuietSeconds: CFTimeInterval { min(minimumLiveCardSeconds, Self.foldQuietSeconds) }
    private var groupIDByRawItemID: [String: String] = [:]
    /// Rows kept taller than their content so answer text below never moves up (see
    /// "Answers never jump upward").
    private var heldShrinkIDs: Set<String> = []
    /// `Commands` sections kept as a list though they are over
    /// `PCodeToolGrouper.sectionListLimit` (see `holdCommandSectionFolds`).
    private var listedSectionIDs: Set<String> = []
    /// Settled commands kept below their stretch's rollup rather than joining its folded
    /// `Commands` section (see `holdCommandSectionFolds`).
    private var tailHeldCommandIDs: Set<String> = []
    private var sectionFoldCheckPending = false
    /// Rows the reader just expanded or collapsed: their next height change is theirs.
    private var userResizedIDs: Set<String> = []
    private var activeFoldGhostLayers: [CALayer] = []
    private var reusePools: [PCodeTranscriptItem.Kind: [any PCodeTranscriptRowHosting]] = [:]
    /// Parked with its row views let go (`releaseCachesForParking`): nothing mounts until it
    /// joins a window again, which remounts the rows in view.
    private(set) var isParkedUnmounted = false
    /// Width-independent row text (parsed Markdown, tool and note strings) by item ID, so
    /// remounting a row or rewrapping at a new width only re-runs layout. Entries are dropped
    /// when their item changes (`removeAttributedCache`) or the look does (`clearAttributedCache`).
    private var attributedCache: [String: (value: NSAttributedString, seq: UInt64)] = [:]
    /// Insertion order for eviction; an entry whose `seq` no longer matches the cache is stale.
    private var attributedCacheOrder: [(id: String, seq: UInt64)] = []
    private var attributedCacheOrderHead = 0
    private var attributedCacheSeq: UInt64 = 0
    private(set) var attributedCacheCost = 0
    /// The newest row too big for the budget (`attributedCacheCost`), held outside it so a giant
    /// answer on screen is parsed once rather than on every remount and rewrap. The next
    /// oversized row replaces it.
    private var oversizedAttributed: (id: String, value: NSAttributedString)?
    /// Collapsed tool rows' trailing metadata (`"j7 · 12 lines"`) by item ID and revision, so
    /// remounting skips the output line count and summary regex.
    private var toolTrailingMetaCache: [String: (revision: UInt64, isExpanded: Bool, meta: String?)] = [:]
    private struct NaturalMeasure {
        let width: CGFloat
        var tableMetrics: PCodeTableMetrics?
    }
    /// `naturalMeasure` per item ID, valid for that revision and typography; invalidated with the attributed cache.
    private var naturalWidthCache: [String: (revision: UInt64, typography: PCodeTypographySnapshot, measure: NaturalMeasure)] = [:]
    /// What the attributed cache may hold, in UTF-16 units plus a per-entry overhead
    /// (`attributedCacheEntryOverhead`): room for every row of a long transcript, so a width
    /// change re-lays out text without re-parsing it, while bounding a huge one.
    static let attributedCacheCostLimit = 1_500_000
    static let attributedCacheEntryOverhead = 64
    private var appearanceGeneration: UInt64 = 0
    private var lastContentWidth: CGFloat = 0
    private var lastClipOriginY: CGFloat = 0
    private var lastReconciledClipHeight: CGFloat = 0
    /// Blank space kept below the content so a pinned view never scrolls back up.
    ///
    /// When content at the bottom shrinks (a finished tool folding into its group, a new row
    /// measuring shorter than its estimate), moving the origin up to the new bottom would drag
    /// the whole scrollback downward on screen, against the direction it streams. Instead the
    /// document keeps its height and later growth fills the gap before scrolling resumes.
    private var bottomSlack: CGFloat = 0
    /// Set while `reloadHistory` replays a conversation into `rawItems`.
    private var isReloadingHistory = false
    /// Inside `coalescingProjection(deferringMounts: true)`: rows mount when it ends.
    private var defersMounts = false
    /// Nesting depth of `coalescingProjection`; while above zero, unrevealed upserts change
    /// only `rawItems` and leave one projection pending.
    private var projectionBatchDepth = 0
    /// `rawItems` changed under `coalescingProjection` without a projection; displayed
    /// `items` (and the maps derived from them) are stale until `flushPendingProjection`.
    private var projectionPending = false
    /// Whole-transcript projections so far. Each one re-groups every row, so tests and
    /// benchmarks count them to catch per-event projection creeping back into a batch.
    private(set) var projectionCount = 0
    /// Set while `settlingAtTrueBottom` runs: shrinks then leave no slack.
    private var isSettlingBottom = false
    /// Content height (without slack) at the last `applyDocumentHeight`, to tell shrink from growth.
    private var lastAppliedContentHeight: CGFloat = 0
    private var lastMountedRange: Range<Int> = 0..<0
    private var isApplyingDocumentHeight = false
    private var hoveredItemID: String?
    /// Dwell-to-peek on collapsed rows (`PCodeRowPeek.swift`).
    lazy var rowPeek: PCodeRowPeekScheduler = {
        let scheduler = PCodeRowPeekScheduler()
        scheduler.onShow = { [weak self] id in self?.showRowPeek(for: id) }
        scheduler.onHide = { [weak self] in self?.hideRowPeek() }
        scheduler.onActiveChange = { [weak self] active in self?.setRowPeekEventMonitor(active: active) }
        return scheduler
    }()
    var rowPeekView: PCodeRowPeekView?
    /// The shown peek's row as it was when the peek opened (`validateRowPeek`).
    var rowPeekShownState: (id: String, revision: UInt64, frame: CGRect)?
    /// Closes the peek on any click or key press in the window while one is pending or shown.
    var rowPeekEventMonitor: Any?
    private var liveRunningTimer: Timer?
    private var runningToolIDs: Set<String> = []
    /// Running commands already redrawn with their newest output line (`showDueLiveOutput`).
    private var liveOutputShownIDs: Set<String> = []

    // Settle-then-reveal streaming state
    private struct ActiveStreamingMessage {
        let id: String
        var settler: PCodeMarkdownSettler
        var emittedBlockCount: Int
        var codeGroupCounter: Int
        var activeCodeGroupID: String? = nil
    }

    private var activeStream: ActiveStreamingMessage?
    private var lastTurnAnswer: (messageID: String, lastItemID: String, fullMarkdown: String)?
    private var revealQueue = PCodeRevealQueue()
    private var smoothGlide = PCodeSmoothScrollGlide()
    /// True from a turn's start until it finishes. Reveals and bottom glides are how the model
    /// is seen writing, so once it is false nothing starts one for content already there:
    /// played later (on scrolling down, or returning to the pane) they look like the model
    /// writing its answer again. A side turn ending under a main turn leaves it set.
    private(set) var isTurnStreaming = false
    /// The turns `isTurnStreaming` covers: the conversation's own, and a side question open
    /// on top of it. The reducer draws tool and thinking rows by `upsertItem`, so nothing
    /// would set the flag again if a side turn's end cleared it mid-turn.
    private var mainTurnStreaming = false
    private var sideTurnOpen = false
    /// A running command's output is live too, and background jobs outlast their turn.
    private var followsLiveOutput: Bool { isTurnStreaming || !runningToolIDs.isEmpty }
    var followsStreamingGrowth: Bool {
        smoothGlide.isActive && !smoothGlide.isResumeGlide && stickyBottom.shouldProgrammaticallyPin
    }
    private var lastDisplayLinkTargetTimestamp: CFTimeInterval?
    private var streamingTurnCounter: Int = 0
    /// The last row of a failed turn whose status badge its error note replaced, with the
    /// spacing it had before taking the turn's closing gap (`upsertNote`).
    private var failedTurnTail: (id: String, spacingAfter: CGFloat)?
    /// The gap that closes a turn that ended without an answer.
    nonisolated static let turnEndSpacing: CGFloat = 22
    /// What the user had seen when this session was opened unread (`showNewDivider`).
    private var newDividerPosition: PCodeNewDivider.Position?
    /// The first new raw row, resolved from `newDividerPosition` for the rows loaded now.
    private var newDividerItemID: String?
    private var newDividerScrollPending = false
    private var newDividerWantsScroll = false
    private var preferUnreadAnswer = false
    private var previousReadingPosition: PCodeTranscriptPosition?
    var onReturnToPreviousVisibilityChanged: ((Bool) -> Void)?
    private var newDividerView: PCodeNewDividerView?
    /// The guides joining expanded sub-agents to their nested rows (`PCodeNestingGuides`),
    /// under the rows. Created with the first guide.
    private var nestingGuideLayer: CAShapeLayer?
    private(set) var shownNestingGuides: [PCodeNestingGuides.Guide] = []
    /// The `appearanceGeneration` the guides were last coloured for.
    private var nestingGuideAppearance: UInt64?
    /// Following the bottom stops once the turn's answer reaches the top of the viewport, so
    /// streaming never scrolls an unread answer out of sight (see "Answer hold"). Off by
    /// default; live panes and Peek turn it on.
    var holdsAtAnswers = false
    /// The answer auto-scroll last stopped at or already passed; each answer holds once.
    private var answerHoldDoneID: String?
    /// The answer following is paused at, until the reader scrolls past its top or it folds.
    private var heldAnswerID: String?
    /// Set by `revealLatestAnswer` until the viewport has a size to place the answer in.
    private var answerRevealPending = false
    /// The user scrolled (wheel, trackpad or the jump pill) to the transcript's end.
    var onUserScrolledToEnd: (() -> Void)?
    private var streamingMessageCounter: Int = 0
    private var displayLink: CADisplayLink?
    /// True while `stepDisplayLink` scrolls the clip view itself. The glide remounts
    /// right after when the mounted range moved, so `prepareContent` skips its own pass,
    /// which otherwise walked every mounted row on each 120 Hz frame of a stream.
    private var isGlideScrolling = false
    private weak var activityMonitor: PCodeWindowActivityMonitor?
    private var activityToken: UUID?
    private var windowActivity: PCodeWindowActivityState = .active
    private var isDraggingSelection = false
    private var dragMoved = false
    private(set) var previewedLink = false
    private var trackingArea: NSTrackingArea?

    /// Where Copy puts text; tests swap in a private pasteboard.
    var pasteboard: NSPasteboard = .general

    /// Reveal style matching pcode's `paced_scrollback` preference (`typed`, `rows`, `off`).
    var paceMode: PCodeStreamingPaceMode = PCodeStreamingPaceMode.loadDefaultFromPreferences()
    /// Speed multiplier applied to both reveal queue and smooth-scroll conveyor (`1.0` live / `4.0` fast replay).
    var streamingSpeedMultiplier: CGFloat = 1.0
    /// How the ink-sweep frontier line is drawn; pushed to each revealing text view.
    /// Standalone views (tests) stay on `.feather`; `PCodeTranscriptScrollView` applies Settings.
    var revealEffect: PCodeRevealEffect = .feather {
        didSet {
            guard revealEffect != oldValue else { return }
            syncRevealEffectState()
        }
    }
    var revealEffectParams = PCodeRevealEffectParams() {
        didSet {
            guard revealEffectParams != oldValue else { return }
            syncRevealEffectState()
        }
    }
    /// Whether curtain reveals (diffs, code, tools, and all blocks in Rows pace) get the effect too.
    var revealEffectOnBlocks = false
    /// Effect for curtain edges; rise never applies there (it would nudge a whole block).
    var curtainRevealEffect: PCodeRevealEffect { revealEffectOnBlocks ? revealEffect : .feather }
    /// True while at least one settled block is still traversing the reveal queue.
    var hasActiveReveal: Bool { !revealQueue.isEmpty }

    /// True when new streaming content has arrived while the user is scrolled up or away.
    private(set) var hasUnreadStreamingContent: Bool = false
    /// Whether this pane is currently focused and visible to the user (defaults to `true` for standalone views).
    private(set) var isPaneActive: Bool = true
    /// An unfocused or partially covered pane can still be read. Only an invisible one
    /// can leave a streaming row's last painted revision in place indefinitely.
    private var isPaneOnScreen = true
    private var deferredThinkingID: String?
    private var thinkingLayoutWork: DispatchWorkItem?
    /// Pause duration after returning to a `pausedAway` pane before gently resuming auto-scroll.
    var resumingDwellDuration: TimeInterval = 0.8
    private var resumingDwellTimer: Timer?
    private var lastNotifiedJumpToBottomVisible: Bool = false
    /// Invoked whenever the floating "Jump to bottom" pill visibility should change.
    var onJumpToBottomVisibilityChanged: ((Bool) -> Void)?
    /// Invoked whenever the smooth-scroll conveyor glide starts or settles (drives bottom-edge dissolve).
    var onSmoothGlideActiveChanged: ((Bool) -> Void)?
    private var lastNotifiedGlideActive: Bool = false
    /// The rows' total height whenever it changes, for an embedder that sizes itself to
    /// its content (an inspector card's transcript) instead of filling a pane.
    var onContentHeightChange: ((CGFloat) -> Void)?
    private var lastReportedContentHeight: CGFloat = -1
    /// Invoked whenever the turn visible near the top of the viewport changes (drives Tree scroll-spy).
    var onVisibleTurnChanged: ((String?) -> Void)?
    /// Restores context before `turnID` and puts its prompt in the composer to edit & fork.
    var onEditAndForkTurn: ((String) -> Void)?
    /// Restores context after `turnID` so the next message branches from there.
    var onBranchFromTurn: ((String) -> Void)?
    /// Switches the active branch to `targetNodeID` (from the inline sibling branch switcher).
    var onSwitchBranchTarget: ((String) -> Void)?
    /// Opens the Fork-into-new-session sheet anchored to `turnID`.
    var onForkSessionFromTurn: ((_ turnID: String, _ turnNumber: Int?, _ promptExcerpt: String) -> Void)?
    /// False while a live Peek shows this transcript: a click there must not take the
    /// keyboard from the selected session.
    var focusesOnClick = true
    /// Opens the Conversation Tree popup focused on `turnID`.
    var onShowTurnInTree: ((String) -> Void)?
    /// Latest conversation-tree snapshot (active head, sibling switchers, busy flag).
    private(set) var treeSnapshot = PCodeTranscriptTreeSnapshot()
    private(set) var lastNotifiedVisibleTurnID: String?
    /// Compact index of prompt items carrying a `turnID`, rebuilt with `itemIndexByID` for O(turns) scroll-spy.
    private var taggedTurnIndices: [(index: Int, turnID: String)] = []
    /// Number of items currently queued in the visual reveal queue.
    var pendingRevealCount: Int { revealQueue.entries.count }
    /// True while either the reveal queue or the 120Hz smooth-scroll conveyor has active work.
    var isStreamingAnimationActive: Bool {
        !revealQueue.isEmpty || smoothGlide.isActive
    }
    /// True while gently catching up after returning to a paused pane.
    var isResumeGlideActive: Bool {
        smoothGlide.isResumeGlide && smoothGlide.isActive
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    init(
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        highlighter: any PCodeSyntaxHighlighter = PCodePrismSyntaxHighlighter.shared
    ) {
        self.typography = typography
        self.theme = theme
        self.highlighter = highlighter
        super.init(frame: .zero)
        wantsLayer = true
        autoresizingMask = [.width]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopDisplayLink()
        stopLiveRunningTimer()
        cancelResumingDwellTimer()
    }

    /// Route clicks on explicit buttons/scrollers and scroll events on horizontal code/table
    /// scroll views to those views, while owning all text selection drags directly on `self`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        if let hit = super.hitTest(point) {
            if hit is NSButton || hit is NSScroller {
                return hit
            }
            var ancestor: NSView? = hit
            while let current = ancestor, current !== self {
                // The SwiftUI footers handle their own controls, including spinner selection.
                if current === resultFooterView || current === answerHeading || current === turnPhaseView { return hit }
                if current is NSButton || current is NSScroller {
                    return current
                }
                if current is PCodeHorizontalBlockScrollView {
                    return current
                }
                ancestor = current.superview
            }
        }
        return self
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            rowPeek.cancel()
            setRowPeekEventMonitor(active: false)
            clearActiveFoldGhostLayers()
            completeAllReveals()
            // Land a glide in flight rather than drop it: nothing steps it while detached, and
            // dropping it left a pinned view short of the bottom until the next growth.
            if smoothGlide.isActive, stickyBottom.shouldProgrammaticallyPin {
                applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
            }
            resetSmoothGlide()
            stopDisplayLink()
            stopLiveRunningTimer()
            cancelResumingDwellTimer()
            cancelThinkingLayout()
            widthSettleWorkItem?.cancel()
            widthSettleWorkItem = nil
            heldFoldToken = 0
            tickerRefreshToken &+= 1
            flushDeferredSettles()
            if stickyBottom.mode == .resumingDwell {
                stickyBottom.didLeavePane()
                refreshJumpToBottomVisibility()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let activityMonitor, let activityToken {
            activityMonitor.removeObserver(activityToken)
        }
        activityMonitor = nil
        activityToken = nil
        if let window {
            let monitor = PCodeWindowActivityMonitor.forWindow(window)
            activityMonitor = monitor
            activityToken = monitor.addObserver(owner: self) { [weak self] state in
                guard let self else { return }
                self.windowActivity = state
                self.displayLink?.preferredFrameRateRange = Self.displayLinkFrameRate(for: state)
                if state.isVisible { self.flushThinkingLayout() }
            }
            layoutEngine.backingScale = window.backingScaleFactor
            if isStreamingAnimationActive {
                ensureDisplayLinkRunning()
            }
            syncLiveRunningTimer()
            if !heldOpenIDs.isEmpty && heldFoldToken == 0 && minimumLiveCardSeconds > 0 {
                armHeldFoldTimer(after: max(0.05, cardQuietSeconds))
            }
            // Parked rows were let go (`releaseCachesForParking`): mount them again where they
            // were. Heights and scroll origin were kept, so each row remeasures to the height it
            // already has and nothing on screen moves.
            // After a width change off screen the rows rewrap, so a pinned view settles at the
            // true bottom as `setFrameSize` would have had it still been mounted.
            if isParkedUnmounted {
                isParkedUnmounted = false
                if isWidthSettling && stickyBottom.shouldProgrammaticallyPin {
                    settlingAtTrueBottom { mountViews(in: pcodeClipViewportRect) }
                } else {
                    mountViews(in: pcodeClipViewportRect)
                }
                // Detaching can discard the last queued tree update. A parked view
                // resumes without reloading history, so report its viewport again.
                lastNotifiedVisibleTurnID = nil
                updateVisibleTurnIfNeeded()
            }
            // A width change that left with the view settles now it can mount the overscan band.
            if isWidthSettling { noteWidthChanged() }
            // History loaded before joining a window (e.g. a Peek card) never got to schedule.
            scheduleOffscreenMeasuring()
        }
    }

    private func trackRunningState(for item: PCodeTranscriptItem) {
        if case .tool(let call, _) = item.payload, call.isRunning && call.startedAt != nil {
            runningToolIDs.insert(item.id)
        } else {
            runningToolIDs.remove(item.id)
        }
        syncLiveRunningTimer()
        updateVisibleTurnIfNeeded()
    }

    private func syncLiveRunningTimer() {
        guard isPaneOnScreen, !runningToolIDs.isEmpty, window != nil else {
            stopLiveRunningTimer()
            return
        }
        guard liveRunningTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshRunningCards()
        }
        // A seconds counter: let the system batch the wakeups.
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        liveRunningTimer = timer
    }

    private func refreshRunningCards() {
        let now = Date()
        for id in runningToolIDs {
            (mountedViews[id] as? PCodeToolCardView)?.updateLiveElapsed(now: now)
        }
        showDueLiveOutput(now: now)
    }

    private func stopLiveRunningTimer() {
        liveRunningTimer?.invalidate()
        liveRunningTimer = nil
    }

    /// Redraw the running commands that have now run long enough to show their newest output
    /// line (`PCodePeekToolCall.showsLiveOutput`). The row's text depends on the clock there,
    /// and a command that printed early and then went quiet sends nothing to redraw it.
    private func showDueLiveOutput(now: Date) {
        liveOutputShownIDs.formIntersection(runningToolIDs)
        var redraw = false
        for id in runningToolIDs where !liveOutputShownIDs.contains(id) {
            guard let index = itemIndexByID[id],
                  case .tool(let call, _) = items[index].payload,
                  PCodeToolCardView.latestOutputLine(for: call, now: now) != nil
            else { continue }
            liveOutputShownIDs.insert(id)
            removeAttributedCache(for: id)
            appliedStates.removeValue(forKey: id)
            if mountedViews[id] == nil {
                layoutEngine.markUnmeasured(at: index)
            }
            redraw = true
        }
        if redraw {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        // Resting on a scrollable peek keeps it (and its row's hover) open.
        if isPointerOverRowPeek(event.locationInWindow) {
            updateRowPeekHover()
            NSCursor.arrow.set()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        updateHover(at: point)
        let superPoint = superview?.convert(event.locationInWindow, from: nil) ?? point
        if let hit = super.hitTest(superPoint), hit is NSButton || hit is NSScroller {
            if let disclosure = hit as? PCodeDisclosureHeaderButton,
               disclosure.linkURL(at: disclosure.convert(event.locationInWindow, from: nil)) != nil
            {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }
        if linkURL(at: point) != nil {
            NSCursor.pointingHand.set()
        } else if let idx = layoutEngine.itemIndex(atY: point.y),
                  items.indices.contains(idx),
                  items[idx].kind == .answerActions
        {
            NSCursor.arrow.set()
        } else {
            NSCursor.iBeam.set()
        }
    }

    private func updateHover(at point: CGPoint) {
        defer { updateRowPeekHover() }
        guard let idx = layoutEngine.itemIndex(atY: point.y),
              items.indices.contains(idx)
        else {
            setHoveredItemID(nil)
            return
        }
        let id = items[idx].id
        guard let rowView = mountedViews[id], rowView.frame.contains(point),
              rowView.hoverRegionContains(rowView.convert(point, from: self))
        else {
            setHoveredItemID(nil)
            return
        }
        setHoveredItemID(id)
    }

    private func setHoveredItemID(_ newID: String?) {
        guard hoveredItemID != newID else { return }
        if let old = hoveredItemID {
            mountedViews[old]?.setHovered(false)
        }
        hoveredItemID = newID
        if let id = newID {
            mountedViews[id]?.setHovered(true)
        }
    }

    func clearRowHover() {
        setHoveredItemID(nil)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredItemID(nil)
        rowPeek.hoverChanged(to: nil)
        NSCursor.arrow.set()
    }

    /// Tell the peek scheduler what the pointer rests on: a collapsed row with something
    /// to peek, and never while a mouse button is down (drag-selecting).
    private func updateRowPeekHover() {
        guard !isDraggingSelection, NSEvent.pressedMouseButtons == 0 else {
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
        guard let id = hoveredItemID, mountedViews[id]?.peekAnchorRect != nil
        else {
            rowPeek.hoverChanged(to: nil)
            return
        }
        rowPeek.hoverChanged(to: id)
    }

    // MARK: Row secondary actions (hover controls and accessibility)

    /// A tool row's inspect action: the sub-agent, the file it read, or the command.
    func toolInspectAction(itemID: String, call: PCodePeekToolCall) -> (() -> Void)? {
        let rawCallID = itemID.hasPrefix("call-") ? String(itemID.dropFirst(5)) : itemID
        if call.isDelegate, let onInspectAgent {
            return { [weak self] in self?.rowPeek.cancel(); onInspectAgent(rawCallID) }
        }
        if PCodeReadFileReference.isInspectableFileTool(call.name),
           let ref = PCodeReadFileReference.parse(detail: call.detail),
           let onInspectFile {
            return { [weak self] in self?.rowPeek.cancel(); onInspectFile(ref.path, ref.startLine, ref.endLine) }
        }
        if PCodeInspectorCommandsStore.isActivityTool(
            name: call.name,
            command: call.command,
            toolKind: call.toolKind,
            isBackgroundJob: call.isBackgroundJob
        ), let onInspectCommand {
            return { [weak self] in self?.rowPeek.cancel(); onInspectCommand(rawCallID, call.command) }
        }
        return nil
    }

    /// A group row's inspect action: its parent sub-agent when nested, otherwise the most
    /// telling command in it (the last failure, else the last command).
    func groupInspectAction(
        at index: Int,
        item: PCodeTranscriptItem,
        payload: PCodeToolGroupPayload
    ) -> (action: () -> Void, tooltip: String)? {
        if payload.isNestedGroup {
            guard let onInspectAgent else { return nil }
            var parentCallID: String?
            var scan = index - 1
            while scan >= 0, items.indices.contains(scan) {
                let candidate = items[scan]
                if candidate.depth < item.depth {
                    if case .tool(let parentCall, _) = candidate.payload, parentCall.isDelegate {
                        parentCallID = candidate.id.hasPrefix("call-")
                            ? String(candidate.id.dropFirst(5))
                            : candidate.id
                    }
                    break
                }
                scan -= 1
            }
            guard let parentCallID, !parentCallID.isEmpty else { return nil }
            return ({ [weak self] in self?.rowPeek.cancel(); onInspectAgent(parentCallID) }, "Focus in Sub-agent Overview")
        }
        guard let onInspectCommand else { return nil }
        func isActivity(_ call: PCodePeekToolCall) -> Bool {
            PCodeInspectorCommandsStore.isActivityTool(
                name: call.name,
                command: call.command,
                toolKind: call.toolKind,
                isBackgroundJob: call.isBackgroundJob)
        }
        let target = payload.entries.last(where: { entry in
            if case .tool(let call) = entry.content { return isActivity(call) && (call.failed || call.exitedNonZero) }
            return false
        }) ?? payload.entries.last(where: { entry in
            if case .tool(let call) = entry.content { return isActivity(call) }
            return false
        })
        guard let target, case .tool(let call) = target.content else { return nil }
        let rawCallID = target.id.hasPrefix("call-") ? String(target.id.dropFirst(5)) : target.id
        return ({ [weak self] in self?.rowPeek.cancel(); onInspectCommand(rawCallID, call.command) }, "Show in Activity")
    }

    func diffInspectAction(payload: PCodeDiffPayload) -> (() -> Void)? {
        onInspectDiff.map { handler in
            { [weak self] in self?.rowPeek.cancel(); handler(payload.callID, payload.path) }
        }
    }

    func diffOpenFileAction(payload: PCodeDiffPayload) -> (() -> Void)? {
        guard !payload.path.isEmpty, let onInspectFile else { return nil }
        return { [weak self] in self?.rowPeek.cancel(); onInspectFile(payload.path, nil, nil) }
    }

    /// The row's hover-only controls as accessibility custom actions, so VoiceOver and
    /// keyboard users reach them without a pointer: inspect, open file, copy.
    func rowAccessibilityActions(at index: Int) -> [NSAccessibilityCustomAction] {
        guard items.indices.contains(index) else { return [] }
        let item = items[index]
        func action(_ name: String, _ body: @escaping () -> Void) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) { body(); return true }
        }
        func copy(_ text: String) -> () -> Void {
            {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        }
        var actions: [NSAccessibilityCustomAction] = []
        switch item.payload {
        case .tool(let call, _):
            if let inspect = toolInspectAction(itemID: item.id, call: call) {
                let name = call.isDelegate
                    ? "Focus in Sub-agent Overview"
                    : (PCodeReadFileReference.isInspectableFileTool(call.name)
                        ? "Open file in Inspector"
                        : "Open command in Inspector")
                actions.append(action(name, inspect))
            }
            let text = !call.output.isEmpty ? call.output : call.summaryText
            if !text.isEmpty { actions.append(action("Copy", copy(text))) }
        case .toolGroup(let payload):
            if let inspect = groupInspectAction(at: index, item: item, payload: payload) {
                actions.append(action(inspect.tooltip, inspect.action))
            }
        case .diff(let payload, _):
            if let inspect = diffInspectAction(payload: payload) {
                actions.append(action("Open diff in Inspector", inspect))
            }
            if let open = diffOpenFileAction(payload: payload) {
                actions.append(action("Open file in Inspector", open))
            }
            if !payload.patch.isEmpty { actions.append(action("Copy patch", copy(payload.patch))) }
        default:
            break
        }
        return actions
    }

    func mountedRow(forItemID id: String) -> (any PCodeTranscriptRowHosting)? {
        mountedViews[id]
    }

    func item(withID id: String) -> PCodeTranscriptItem? {
        guard let index = itemIndexByID[id], items.indices.contains(index) else { return nil }
        return items[index]
    }


    /// Replace all transcript items (e.g. when opening Peek or loading history).
    /// Settled history gets no reveal animation.
    func setItems(_ newItems: [PCodeTranscriptItem], pinToBottom: Bool) {
        setItems(newItems, precomputedProjection: nil, pinToBottom: pinToBottom)
    }

    /// Replace all transcript items with a history pre-reduced (and optionally pre-projected)
    /// off the main thread. Never publishes an empty frame while swapping rows.
    func setPreparedHistory(
        _ prepared: PCodePreparedHistory,
        showThinking thinking: Bool? = nil,
        pinToBottom: Bool = true
    ) {
        streamingTurnCounter = max(streamingTurnCounter, prepared.streamingTurnCounter)
        streamingMessageCounter = max(streamingMessageCounter, prepared.streamingMessageCounter)
        let effectiveThinking = prepared.showThinkingOverride ?? thinking ?? showThinking
        if effectiveThinking != showThinking {
            isReloadingHistory = true
            setShowThinking(effectiveThinking, animate: false)
            isReloadingHistory = false
        }
        let preprojected = prepared.matchingProjection(
            groupTools: groupTools,
            demoteNotes: demoteNotes,
            showThinking: showThinking, autoExpand: autoExpand)
        setItems(prepared.rawItems, precomputedProjection: preprojected, pinToBottom: pinToBottom)
        if pinToBottom {
            scrollToBottomAndPin()
        }
        revealNewDivider()
    }

    private func setItems(
        _ newItems: [PCodeTranscriptItem],
        precomputedProjection: PCodeToolGrouper.Projection?,
        pinToBottom: Bool
    ) {
        rowPeek.cancel()
        clearAnswerHeading(duringReset: true)
        notifySearchContentWillChange()
        lastTurnAnswer = nil
        failedTurnTail = nil
        expandedGroupIDs.removeAll(keepingCapacity: false)
        collapsedGroupIDs.removeAll(keepingCapacity: false)
        expandedNoteIDs.removeAll(keepingCapacity: false)
        toggledEventIDs.removeAll()
        absorbPulseByGroupID.removeAll(keepingCapacity: false)
        activeSinceByRawID.removeAll(keepingCapacity: false)
        heldOpenSince.removeAll(keepingCapacity: false)
        heldBatchStartedAt = nil
        heldFoldToken = 0
        deferredSettles.removeAll(keepingCapacity: false)
        tickerDwellByRowID.removeAll(keepingCapacity: false)
        tickerRefreshToken &+= 1
        liveOutputShownIDs.removeAll(keepingCapacity: false)
        cancelThinkingLayout()
        deferredThinkingID = nil
        heldShrinkIDs.removeAll(keepingCapacity: false)
        listedSectionIDs.removeAll(keepingCapacity: false)
        tailHeldCommandIDs.removeAll(keepingCapacity: false)
        userResizedIDs.removeAll(keepingCapacity: false)
        let loadNow = CACurrentMediaTime()
        for item in newItems where PCodeToolGrouper.isActive(item) {
            activeSinceByRawID[item.id] = loadNow
        }
        clearActiveFoldGhostLayers()
        // A wholesale replace projects everything itself.
        projectionPending = false
        rawItems = newItems
        resetBottomSlack()
        rebuildRawItemIndexMap()
        let projection = precomputedProjection?.groupingEvents(open: toggledEventIDs) ?? projectRawItems()
        var projectedItems = projection.items
        if precomputedProjection == nil {
            Self.normalizeStackedToolSpacings(&projectedItems)
        }
        items = projectedItems
        groupIDByRawItemID = projection.groupIDByRawItemID
        narrationIDByRawItemID = projection.narrationIDByRawItemID
        rebuildItemIndexMap()
        invalidateSearchIndex()
        // A wholesale replace is a fresh view of the conversation, not something streaming in:
        // its answer was not watched arriving, so landing on the bottom never holds on it.
        heldAnswerID = nil
        answerHoldDoneID = pinToBottom ? PCodeNarration.latestAnswerStart(in: items)?.messageID : nil
        accessibilityRowProxies.removeAll(keepingCapacity: false)
        selection = nil
        hoveredItemID = nil
        activeStream = nil
        isTurnStreaming = false
        mainTurnStreaming = false
        sideTurnOpen = false
        revealQueue.reset()
        cancelResumingDwellTimer()
        resetSmoothGlide()
        setHasUnreadStreamingContent(false)
        clearAttributedCache()
        stopDisplayLink()
        recycleAllMountedViews()
        lastMountedRange = 0..<0

        layoutEngine.backingScale = window?.backingScaleFactor ?? 2
        let estimates = items.map { item in
            (id: item.id, estimatedHeight: estimatedHeight(for: item), spacingAfter: item.spacingAfter)
        }
        layoutEngine.reset(items: estimates)
        answerStartedAt = nil
        installAnswerHeading(live: false, duringReset: true)

        if pinToBottom {
            stickyBottom.pinToBottom(isPaneActive: isPaneActive)
        } else {
            stickyBottom.unpinForUserAction()
        }
        refreshJumpToBottomVisibility()

        let width = max(1, enclosingScrollView?.contentSize.width ?? bounds.width)
        lastContentWidth = width
        if pinToBottom {
            settlingAtTrueBottom {
                applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
                mountViews(in: pcodeClipViewportRect)
            }
        } else {
            applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: false, allowSmoothGlide: false)
            if let scrollView = enclosingScrollView {
                let topOrigin = CGPoint(x: 0, y: -scrollView.contentInsets.top)
                isApplyingDocumentHeight = true
                scrollView.contentView.scroll(to: topOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                lastClipOriginY = topOrigin.y
                isApplyingDocumentHeight = false
            }
            mountViews(in: pcodeClipViewportRect)
        }
        runningToolIDs.removeAll(keepingCapacity: true)
        for item in items {
            if case .tool(let call, _) = item.payload, call.isRunning && call.startedAt != nil {
                runningToolIDs.insert(item.id)
            }
        }
        syncLiveRunningTimer()
        lastNotifiedVisibleTurnID = nil
        updateVisibleTurnIfNeeded()
    }

    /// Keep the visible rows (including their scroll position and nonempty state) until
    /// the replacement is ready. Replay can write directly to the displayed items and
    /// layout engine, so batching projection alone doesn't isolate it from the old rows.
    func replaceHostHistory(showThinking thinking: Bool?, replay: (PCodeTranscriptDocumentView) -> Void) {
        guard !items.isEmpty else {
            if let thinking { setShowThinking(thinking, animate: false) }
            reloadHistory { replay(self) }
            return
        }
        let staging = PCodeTranscriptDocumentView(typography: typography, theme: theme, highlighter: highlighter)
        staging.isReloadingHistory = true
        staging.streamingTurnCounter = streamingTurnCounter
        staging.streamingMessageCounter = streamingMessageCounter
        staging.showThinking = thinking ?? showThinking
        staging.groupTools = groupTools
        staging.autoExpand = autoExpand
        staging.demoteNotes = demoteNotes
        replay(staging)

        streamingTurnCounter = staging.streamingTurnCounter
        streamingMessageCounter = staging.streamingMessageCounter
        isReloadingHistory = true
        setShowThinking(staging.showThinking, animate: false)
        isReloadingHistory = false
        setItems(staging.rawItems, pinToBottom: true)
        scrollToBottomAndPin()
        revealNewDivider()
    }

    /// Apply a burst of live changes (a host's catch-up on connect) with at most one
    /// projection per run of upserts instead of one per upsert. Each projection re-groups
    /// every row, so per-upsert it made catching up on a long busy turn quadratic and held
    /// the main thread for seconds. Unlike `reloadHistory`, live state (streaming message,
    /// held cards, expanded groups, scroll position) carries through.
    ///
    /// Prose between tool calls still projects mid-batch, since it needs current rows. With
    /// `deferringMounts` those projections draw nothing: rows mount once, where the batch ends,
    /// rather than laying out every row the tail passes on its way there.
    func coalescingProjection(deferringMounts: Bool = false, _ body: () -> Void) {
        projectionBatchDepth += 1
        let startsMountDeferral = deferringMounts && !defersMounts
        if startsMountDeferral { defersMounts = true }
        defer {
            projectionBatchDepth -= 1
            if projectionBatchDepth == 0 { flushPendingProjection() }
            if startsMountDeferral {
                defersMounts = false
                mountViews(in: pcodeClipViewportRect)
            }
        }
        body()
    }

    /// Bring displayed `items` up to date with `rawItems` after batched upserts. Every
    /// change other than an unrevealed upsert calls this first, so it sees current rows.
    private func flushPendingProjection() {
        guard projectionPending else { return }
        projectionPending = false
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil)
    }

    /// Replace the transcript with a whole conversation that `replay` builds through the usual
    /// upserts, then land on its bottom. While it runs, rows change only in `rawItems`;
    /// projection, layout and mounting happen once at the end, where per-event they made a
    /// long session's replay quadratic (each tool call re-projected every row before it).
    func reloadHistory(_ replay: () -> Void) {
        setItems([], pinToBottom: true)
        isReloadingHistory = true
        replay()
        isReloadingHistory = false
        setItems(rawItems, pinToBottom: true)
        scrollToBottomAndPin()
        revealNewDivider()
    }

    // MARK: - ID-Addressed Upsert & Streaming Pipeline

    private func rebuildRawItemIndexMap() {
        rawItemIndexByID.removeAll(keepingCapacity: true)
        for (idx, item) in rawItems.enumerated() {
            rawItemIndexByID[item.id] = idx
        }
    }

    private func rebuildItemIndexMap() {
        itemIndexByID.removeAll(keepingCapacity: true)
        taggedTurnIndices.removeAll(keepingCapacity: true)
        for (idx, item) in items.enumerated() {
            indexDisplayItem(item, at: idx)
        }
    }

    private func indexDisplayItem(_ item: PCodeTranscriptItem, at index: Int) {
        itemIndexByID[item.id] = index
        if let tid = item.turnID, !tid.isEmpty {
            taggedTurnIndices.append((index, tid))
        }
    }

    /// Backfill `turnID` on untagged main `.prompt` items (from live RPC `turn_started` calls)
    /// using the authoritative root-to-active prompt turn IDs from `transcript.jsonl`.
    func reconcilePromptTurnIDs(_ activePromptTurnIDs: [String]) {
        if reconcilePromptTurnIDsCore(activePromptTurnIDs) {
            invalidateTurnActionRowStates()
        }
    }

    private static func reconcileTurnIDs(
        in list: inout [PCodeTranscriptItem],
        activePromptTurnIDs: [String],
        continuationsByPromptTurnID: [String: [String]]
    ) -> Bool {
        var changed = false
        var promptOrder = 0
        for i in list.indices {
            guard list[i].isMainTurnPrompt else { continue }
            defer { promptOrder += 1 }
            if list[i].turnID == nil, promptOrder < activePromptTurnIDs.count {
                let it = list[i]
                list[i] = PCodeTranscriptItem(
                    id: it.id,
                    payload: it.payload,
                    spacingAfter: it.spacingAfter,
                    revision: it.revision,
                    depth: it.depth,
                    turnID: activePromptTurnIDs[promptOrder],
                    isMainTurnPrompt: true,
                    promptSource: it.promptSource)
                changed = true
            }
        }
        guard !continuationsByPromptTurnID.isEmpty else { return changed }

        // Group `.continuation` rows by their enclosing main prompt turn ID, then tail-align
        // untagged live dividers to the remaining disk continuation IDs for that prompt so
        // unseen auto-retries never shift later `/continue` rows or bleed across turns.
        var currentPromptID: String?
        var groups: [String: [Int]] = [:]
        for i in list.indices {
            if list[i].isMainTurnPrompt {
                currentPromptID = list[i].turnID
            } else if case .continuation = list[i].payload, let owner = currentPromptID {
                groups[owner, default: []].append(i)
            }
        }
        for (owner, rowIndices) in groups {
            guard let diskIDs = continuationsByPromptTurnID[owner], !diskIDs.isEmpty else { continue }
            let taggedIDs = Set(rowIndices.compactMap { list[$0].turnID })
            let untagged = rowIndices.filter { list[$0].turnID == nil }
            guard !untagged.isEmpty else { continue }
            let remaining = diskIDs.filter { !taggedIDs.contains($0) }
            guard remaining.count >= untagged.count else { continue }
            let assigned = Array(remaining.suffix(untagged.count))
            for (idx, turnID) in zip(untagged, assigned) {
                let it = list[idx]
                list[idx] = PCodeTranscriptItem(
                    id: it.id,
                    payload: it.payload,
                    spacingAfter: it.spacingAfter,
                    revision: it.revision,
                    depth: it.depth,
                    turnID: turnID,
                    isMainTurnPrompt: false)
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private func reconcilePromptTurnIDsCore(
        _ activePromptTurnIDs: [String],
        continuationsByPromptTurnID: [String: [String]] = [:]
    ) -> Bool {
        guard !activePromptTurnIDs.isEmpty || !continuationsByPromptTurnID.isEmpty else { return false }
        let rawChanged = Self.reconcileTurnIDs(
            in: &rawItems,
            activePromptTurnIDs: activePromptTurnIDs,
            continuationsByPromptTurnID: continuationsByPromptTurnID)
        let displayChanged = Self.reconcileTurnIDs(
            in: &items,
            activePromptTurnIDs: activePromptTurnIDs,
            continuationsByPromptTurnID: continuationsByPromptTurnID)
        let changed = rawChanged || displayChanged
        if changed {
            rebuildItemIndexMap()
            updateVisibleTurnIfNeeded()
        }
        return changed
    }

    /// Apply the latest conversation tree snapshot (sibling branches, HEAD turn, busy state)
    /// and refresh mounted prompt and answer-action rows once.
    func applyTreeSnapshot(_ snapshot: PCodeTranscriptTreeSnapshot) {
        let snapshotChanged = treeSnapshot != snapshot
        treeSnapshot = snapshot
        let reconciled = reconcilePromptTurnIDsCore(
            snapshot.activePromptTurnIDs,
            continuationsByPromptTurnID: snapshot.continuationsByPromptTurnID)
        if snapshotChanged || reconciled {
            invalidateTurnActionRowStates()
        }
    }

    private func invalidateTurnActionRowStates() {
        var invalidated = false
        for item in items {
            switch item.payload {
            case .prompt, .answerActions:
                if appliedStates.removeValue(forKey: item.id) != nil {
                    invalidated = true
                }
            case .prose(_, _, _, let showCopy, _, _):
                if showCopy, appliedStates.removeValue(forKey: item.id) != nil {
                    invalidated = true
                }
            default:
                break
            }
        }
        if invalidated, !isReloadingHistory {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    private var hasAnyTurnAction: Bool {
        onEditAndForkTurn != nil
            || onBranchFromTurn != nil
            || onForkSessionFromTurn != nil
            || onShowTurnInTree != nil
    }

    /// Resolve the conversation turn owning `items[index]`, if it belongs to a main turn with a `turnID`.
    /// Walks backward to the nearest prompt so side turns (`/btw`), `!command` shell rows, and
    /// untagged in-flight turns never inherit an earlier turn's ID.
    func owningTurn(forItemAt index: Int) -> (turnID: String, promptText: String, isPromptRow: Bool)? {
        guard items.indices.contains(index) else { return nil }
        if case .prompt(_, let text, let isSide) = items[index].payload {
            guard !isSide, items[index].isMainTurnPrompt, let tid = items[index].turnID, !tid.isEmpty else {
                return nil
            }
            return (tid, text, true)
        }
        var continuationTurnID: String?
        if case .continuation = items[index].payload {
            guard let tid = items[index].turnID, !tid.isEmpty else { return nil }
            continuationTurnID = tid
        }
        var cursor = index - 1
        while cursor >= 0 {
            let item = items[cursor]
            if case .continuation = item.payload {
                if continuationTurnID == nil {
                    guard let tid = item.turnID, !tid.isEmpty else { return nil }
                    continuationTurnID = tid
                }
                cursor -= 1
                continue
            }
            if case .prompt(_, let text, let isSide) = item.payload {
                if isSide {
                    if continuationTurnID != nil {
                        cursor -= 1
                        continue
                    }
                    return nil
                }
                if !item.isMainTurnPrompt {
                    // `!command` runs outside a turn; mid-turn steering continues the enclosing turn.
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!") {
                        if continuationTurnID != nil {
                            cursor -= 1
                            continue
                        }
                        return nil
                    }
                    cursor -= 1
                    continue
                }
                guard let tid = continuationTurnID ?? item.turnID, !tid.isEmpty else {
                    return nil
                }
                return (tid, text, false)
            }
            cursor -= 1
        }
        if let tid = continuationTurnID {
            return (tid, "", false)
        }
        return nil
    }

    private func buildTurnRowActions(
        forItemAt index: Int,
        copyMarkdown: String? = nil
    ) -> PCodeTurnRowActions? {
        guard hasAnyTurnAction, let turn = owningTurn(forItemAt: index) else { return nil }
        let turnID = turn.turnID
        let promptText = turn.promptText
        let isPromptRow = turn.isPromptRow
        let isHead = (treeSnapshot.activeHeadTurnID == turnID)
        let isBusy = treeSnapshot.isBusy
        return PCodeTurnRowActions(
            turnID: turnID,
            promptText: promptText,
            isActiveHead: isHead,
            isBusy: isBusy,
            onEditAndFork: onEditAndForkTurn.map { cb in { cb(turnID) } },
            onBranchFromHere: onBranchFromTurn.map { cb in { cb(turnID) } },
            onBuildMoreMenu: { [weak self] in
                self?.buildTurnMoreMenu(
                    turnID: turnID,
                    promptText: promptText,
                    answerMarkdown: copyMarkdown,
                    isPromptRow: isPromptRow)
            })
    }

    private func buildPromptSiblingActions(for turnID: String?) -> PCodePromptSiblingActions? {
        guard let turnID,
              !turnID.isEmpty,
              let info = treeSnapshot.siblingInfoByTurnID[turnID],
              let onSwitchBranchTarget
        else { return nil }
        return PCodePromptSiblingActions(
            info: info,
            isBusy: treeSnapshot.isBusy,
            onSelectTarget: onSwitchBranchTarget)
    }

    /// Overflow menu (`⋯`) anchored to a prompt or assistant answer's action row.
    func buildTurnMoreMenu(
        turnID: String,
        promptText: String,
        answerMarkdown: String?,
        isPromptRow: Bool
    ) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let isBusy = treeSnapshot.isBusy
        let isHead = (treeSnapshot.activeHeadTurnID == turnID)
        let busyTip = "Wait for or cancel the current turn before branching"

        var addedBranchSection = false
        if isPromptRow {
            if !promptText.isEmpty, onEditAndForkTurn != nil {
                let item = NSMenuItem(
                    title: "Edit Prompt",
                    action: #selector(editAndForkTurnFromMenu(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = turnID
                item.isEnabled = !isBusy
                item.toolTip = isBusy ? busyTip : "Rewind before this prompt and edit it in the composer"
                menu.addItem(item)
                addedBranchSection = true
            }
        } else {
            if !isHead, onBranchFromTurn != nil {
                let item = NSMenuItem(
                    title: "Branch from Here",
                    action: #selector(branchFromTurnFromMenu(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = turnID
                item.isEnabled = !isBusy
                item.toolTip = isBusy ? busyTip : "Continue from after this answer on a new branch"
                menu.addItem(item)
                addedBranchSection = true
            }
        }
        if onForkSessionFromTurn != nil {
            let item = NSMenuItem(
                title: "Fork into New Session…",
                action: #selector(forkSessionFromTurnFromMenu(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = TurnForkMenuPayload(
                turnID: turnID,
                turnNumber: treeSnapshot.turnNumberByID[turnID],
                promptExcerpt: PCodeConversationTurnNode.singleLineExcerpt(promptText, limit: 120))
            item.isEnabled = true
            menu.addItem(item)
            addedBranchSection = true
        }

        if isPromptRow {
            if !promptText.isEmpty {
                if addedBranchSection { menu.addItem(.separator()) }
                let item = NSMenuItem(
                    title: "Copy Prompt",
                    action: #selector(copyAnswerMarkdown(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = promptText
                item.isEnabled = true
                menu.addItem(item)
            }
        } else if let answerMarkdown, !answerMarkdown.isEmpty {
            if addedBranchSection { menu.addItem(.separator()) }
            let item = NSMenuItem(
                title: "Copy Answer as Markdown",
                action: #selector(copyAnswerMarkdown(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = answerMarkdown
            item.isEnabled = true
            menu.addItem(item)
        }

        if onShowTurnInTree != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(
                title: "Show in Tree",
                action: #selector(showTurnInTreeFromMenu(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = turnID
            item.isEnabled = true
            menu.addItem(item)
        }

        return menu.items.isEmpty ? nil : menu
    }

    /// Look up a canonical (ungrouped) item's index by its stable `id` (`O(1)`).
    func indexOfRawItem(id: String) -> Int? {
        rawItemIndexByID[id]
    }

    /// Look up a displayed item's current index by its stable `id` (`O(1)`).
    func indexOfItem(id: String) -> Int? {
        itemIndexByID[id]
    }

    /// Return whether an existing `.tool`, `.diff`, or `.toolGroup` item is currently expanded by the user.
    func isItemExpanded(id: String) -> Bool {
        if expandedGroupIDs.contains(id) { return true }
        if let rawIdx = rawItemIndexByID[id], rawItems.indices.contains(rawIdx) {
            switch rawItems[rawIdx].payload {
            case .tool(_, let isExpanded), .diff(_, let isExpanded):
                return isExpanded
            case .toolGroup(let payload):
                return payload.isExpanded
            default:
                return false
            }
        }
        guard let idx = itemIndexByID[id], items.indices.contains(idx) else { return false }
        switch items[idx].payload {
        case .tool(_, let isExpanded), .diff(_, let isExpanded):
            return isExpanded
        case .toolGroup(let payload):
            return payload.isExpanded
        default:
            return false
        }
    }

    /// The longest diff a live edit opens with. Longer ones (a new file, a rewrite) arrive
    /// as their one-line row: a screenful of patch per edit is not watching, it is scrolling.
    static let liveEditOpenLineLimit = 60

    /// Whether an edit arriving live opens with its diff showing: a top-level edit, short
    /// enough to read in passing (a streaming preview always is, while it streams), with
    /// "Edits and writes" on under Auto-expand. It then stays open until the reader closes
    /// it, so nothing above later text ever shrinks on its own; a reloaded history starts
    /// folded like any other fresh view.
    func opensLiveEdit(depth: Int, lineCount: Int?) -> Bool {
        guard !isReloadingHistory, depth == 0, autoExpand.contains(.edits) else { return false }
        return (lineCount ?? 0) <= Self.liveEditOpenLineLimit
    }

    private struct FoldSnapshot {
        let targetGroupID: String?
        let rawItemID: String?
        let contentLayer: CALayer
        let originTopY: CGFloat
        let originBottomY: CGFloat
    }

    private func captureRowBitmapLayer(for view: NSView) -> (layer: CALayer, drawnFrame: CGRect)? {
        guard view.bounds.width > 1,
              view.bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let cgImage = rep.cgImage else { return nil }
        let rowLayer = CALayer()
        rowLayer.contents = cgImage
        rowLayer.contentsScale = window?.backingScaleFactor ?? 2.0
        rowLayer.anchorPoint = CGPoint(x: 0, y: 0)
        // Start from where the row is drawn, including any shift still sliding it into place.
        let drawnFrame = view.frame.offsetBy(dx: 0, dy: Self.inFlightShift(of: view))
        rowLayer.bounds = CGRect(origin: .zero, size: drawnFrame.size)
        rowLayer.cornerRadius = view.layer?.cornerRadius ?? 5
        if let masked = view.layer?.maskedCorners {
            rowLayer.maskedCorners = masked
        }
        rowLayer.masksToBounds = true
        return (rowLayer, drawnFrame)
    }

    private func captureFoldSnapshot(for itemID: String) -> FoldSnapshot? {
        captureFoldSnapshot(forRawItemIDs: [itemID])
    }

    /// Snapshot the mounted rows about to fold into their group, in transcript order, so one
    /// motion tucks the whole batch behind the pill. The last row names the group they join.
    private func captureFoldSnapshot(forRawItemIDs itemIDs: [String]) -> FoldSnapshot? {
        guard window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let lastID = itemIDs.last
        else { return nil }
        let lastRawIdx = rawItemIndexByID[lastID]
        var capturedRows: [(layer: CALayer, drawnFrame: CGRect)] = []
        capturedRows.reserveCapacity(itemIDs.count)
        for itemID in itemIDs {
            if let lastRawIdx, let idx = rawItemIndexByID[itemID], !areInSameToolRun(idx, lastRawIdx) {
                continue
            }
            guard let view = mountedViews[itemID], let captured = captureRowBitmapLayer(for: view) else { continue }
            capturedRows.append(captured)
        }
        guard !capturedRows.isEmpty else { return nil }
        let minY = capturedRows.map(\.drawnFrame.minY).min() ?? 0
        let maxY = capturedRows.map(\.drawnFrame.maxY).max() ?? minY
        let container = CALayer()
        container.anchorPoint = CGPoint(x: 0, y: 0)
        container.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: maxY - minY)
        for row in capturedRows {
            row.layer.position = CGPoint(x: row.drawnFrame.minX, y: row.drawnFrame.minY - minY)
            container.addSublayer(row.layer)
        }
        return FoldSnapshot(
            targetGroupID: nil,
            rawItemID: lastID,
            contentLayer: container,
            originTopY: minY,
            originBottomY: maxY)
    }

    /// Snapshot the currently mounted child rows of an expanded tool group or work group so
    /// manual collapse can tuck them cleanly behind the header row instead of popping out.
    private func captureCollapseSnapshot(forGroupID groupID: String, childIDs: [String]) -> FoldSnapshot? {
        guard window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else { return nil }
        let visible = pcodeClipViewportRect
        var capturedRows: [(layer: CALayer, drawnFrame: CGRect)] = []
        capturedRows.reserveCapacity(min(childIDs.count, 24))
        for childID in childIDs {
            guard let view = mountedViews[childID],
                  view.frame.intersects(visible),
                  let captured = captureRowBitmapLayer(for: view)
            else { continue }
            capturedRows.append(captured)
        }
        guard !capturedRows.isEmpty else { return nil }
        let minY = capturedRows.map(\.drawnFrame.minY).min() ?? 0
        let maxY = capturedRows.map(\.drawnFrame.maxY).max() ?? minY
        guard maxY - minY > 1 else { return nil }

        let container = CALayer()
        container.anchorPoint = CGPoint(x: 0, y: 0)
        container.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: maxY - minY)
        for row in capturedRows {
            row.layer.position = CGPoint(x: row.drawnFrame.minX, y: row.drawnFrame.minY - minY)
            container.addSublayer(row.layer)
        }
        return FoldSnapshot(
            targetGroupID: groupID,
            rawItemID: nil,
            contentLayer: container,
            originTopY: minY,
            originBottomY: maxY)
    }

    /// Insert or update a transcript item by its stable `id` (used by both live streaming
    /// and Phase 3 `call_id` snapshot upserts / `parent_call_id` nested inserts).
    @discardableResult
    func upsertItem(
        _ item: PCodeTranscriptItem,
        insertAt: Int? = nil,
        reveal: Bool = false
    ) -> Int {
        // A revealed change may be held back against the rows on screen: make them current.
        if reveal { flushPendingProjection() }
        if let shownAt = deferSettleIfTooSoon(item, reveal: reveal) {
            return shownAt
        }
        let index = applyUpsert(item, insertAt: insertAt, reveal: reveal)
        // A tool call after a held answer makes it narration (folded or not): follow again.
        if heldAnswerID != nil, PCodeNarration.isToolLike(item) {
            flushPendingProjection()
            resumeFollowingIfHeldAnswerBecameNarration()
        }
        return index
    }

    /// Where `rawItemID` is drawn: its own row, or the group it is folded into.
    private func displayIndex(ofRawItemID rawItemID: String) -> Int {
        itemIndexByID[rawItemID]
            ?? (groupIDByRawItemID[rawItemID].flatMap { itemIndexByID[$0] } ?? max(0, items.count - 1))
    }

    /// Hold back a settle that would cut a row's running look short of
    /// `minimumRunningLookSeconds`, returning the row's display index, or nil when `item`
    /// should be applied now.
    private func deferSettleIfTooSoon(_ item: PCodeTranscriptItem, reveal: Bool) -> Int? {
        let isActive = PCodeToolGrouper.isActive(item)
        let canDefer = reveal && !isActive && !isReloadingHistory && window != nil && minimumRunningLookSeconds > 0
        if var waiting = deferredSettles[item.id] {
            if !canDefer {
                // Running again, non-live settle (`reveal: false`), detached view, or hold disabled:
                // drop the deferred entry and apply `item` immediately.
                deferredSettles.removeValue(forKey: item.id)
                return nil
            }
            // More about the same settled call (its summary after its diff): the newest wins,
            // on the timer already running.
            waiting.item = item
            deferredSettles[item.id] = waiting
            return displayIndex(ofRawItemID: item.id)
        }
        guard canDefer,
              let rawIdx = rawItemIndexByID[item.id],
              PCodeToolGrouper.isActive(rawItems[rawIdx]),
              let shownSince = activeSinceByRawID[item.id]
        else { return nil }
        let remaining = minimumRunningLookSeconds - (CACurrentMediaTime() - shownSince)
        guard remaining > 0 else { return nil }

        nextDeferToken &+= 1
        let token = nextDeferToken
        let itemID = item.id
        deferredSettles[itemID] = DeferredSettle(item: item, token: token)
        freezeLiveClock(ofRawItemAt: rawIdx, settlingAs: item)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.deferredSettles[itemID]?.token == token else { return }
            self.applyDeferredSettle(id: itemID)
        }
        return displayIndex(ofRawItemID: itemID)
    }

    /// While a finished call is still drawn as running, its clock shows the time it took
    /// rather than counting on past it (and then jumping back when the row settles).
    private func freezeLiveClock(ofRawItemAt rawIdx: Int, settlingAs settled: PCodeTranscriptItem) {
        let current = rawItems[rawIdx]
        guard case .tool(let call, let isExpanded) = current.payload,
              call.isRunning, !call.isClockFrozen, let startedAt = call.startedAt
        else { return }
        let finalElapsed: Double?
        switch settled.payload {
        case .tool(let done, _): finalElapsed = done.elapsedSeconds
        case .diff(let diff, _): finalElapsed = diff.elapsedSeconds
        default: finalElapsed = nil
        }
        // With no duration reported yet, stay on what the clock last showed (nothing, until
        // it has run long enough to show at all).
        let frozen = call.withFrozenClock(
            elapsedSeconds: finalElapsed ?? (call.liveElapsedText() == nil ? 0 : Date().timeIntervalSince(startedAt)))
        applyUpsert(current.withPayload(.tool(frozen, isExpanded: isExpanded)), insertAt: nil, reveal: false)
    }

    private func applyDeferredSettle(id: String) {
        guard let waiting = deferredSettles.removeValue(forKey: id),
              let rawIdx = rawItemIndexByID[id]
        else { return }
        applyUpsert(Self.carryingExpansion(from: rawItems[rawIdx], to: waiting.item), insertAt: nil, reveal: true)
    }

    /// Settle every row still held in its running look, oldest first: the turn is over (or
    /// was cancelled), and nothing should look as if it were still working.
    func flushDeferredSettles() {
        let waiting = deferredSettles.keys.sorted {
            (rawItemIndexByID[$0] ?? Int.max) < (rawItemIndexByID[$1] ?? Int.max)
        }
        for id in waiting {
            applyDeferredSettle(id: id)
        }
    }

    /// `settled` as it should open now: the reader may have expanded or collapsed the row
    /// since the settle was held back.
    private static func carryingExpansion(
        from current: PCodeTranscriptItem,
        to settled: PCodeTranscriptItem
    ) -> PCodeTranscriptItem {
        let isExpandedNow: Bool
        switch current.payload {
        case .tool(_, let isExpanded), .diff(_, let isExpanded): isExpandedNow = isExpanded
        default: return settled
        }
        switch settled.payload {
        case .tool(let call, let wasExpanded):
            let expanded = isExpandedNow && (call.canExpand || call.isDelegate)
            return expanded == wasExpanded ? settled : settled.withPayload(.tool(call, isExpanded: expanded))
        case .diff(let diff, let wasExpanded):
            return isExpandedNow == wasExpanded ? settled : settled.withPayload(.diff(diff, isExpanded: isExpandedNow))
        default:
            return settled
        }
    }

    /// Whether `rawItems[rawIndex]` is a parent heading nested children (such as a workflow or
    /// sub-agent), matching `PCodeToolGrouper.memberEnd`.
    private func rawItemHasNestedChildren(at rawIndex: Int) -> Bool {
        let parentDepth = rawItems[rawIndex].depth
        var next = rawIndex + 1
        while next < rawItems.count {
            let candidate = rawItems[next]
            if candidate.kind == .thinking && !showThinking {
                next += 1
                continue
            }
            return candidate.depth > parentDepth
        }
        return false
    }

    /// Whether `rawItems[idx]` participates in a top-level (`depth == 0`) groupable tool run,
    /// matching `PCodeToolGrouper.memberEnd`: nested children and parents heading nested children
    /// split surrounding tool runs rather than joining them.
    private func isTopLevelGroupRunMember(at idx: Int) -> Bool {
        let candidate = rawItems[idx]
        return candidate.depth == 0
            && PCodeToolGrouper.isGroupable(candidate)
            && !rawItemHasNestedChildren(at: idx)
    }

    /// Whether `lhs` and `rhs` belong to the same contiguous top-level groupable tool run.
    private func areInSameToolRun(_ lhs: Int, _ rhs: Int) -> Bool {
        let lo = min(lhs, rhs), hi = max(lhs, rhs)
        guard lo >= 0, hi < rawItems.count else { return false }
        for idx in lo...hi {
            let candidate = rawItems[idx]
            if candidate.kind == .thinking && !showThinking { continue }
            if isTopLevelGroupRunMember(at: idx) { continue }
            return false
        }
        return true
    }

    /// Whether another top-level card in the same tool run is still waiting out its
    /// `minimumRunningLookSeconds` in `deferredSettles` (so a non-tail batch can fold together
    /// once the last sibling settles).
    private func hasPendingDeferredSibling(forRawIndex rawIndex: Int) -> Bool {
        guard !deferredSettles.isEmpty else { return false }
        for id in deferredSettles.keys {
            if let idx = rawItemIndexByID[id], idx != rawIndex,
               isTopLevelGroupRunMember(at: idx),
               areInSameToolRun(rawIndex, idx)
            {
                return true
            }
        }
        return false
    }

    private func removeHeldOpen(_ id: String) {
        heldOpenSince.removeValue(forKey: id)
        if heldOpenIDs.isEmpty {
            heldBatchStartedAt = nil
            heldFoldToken = 0
        }
    }

    /// Whether nothing but the rest of its own top-level tool run follows the row at `rawIndex`.
    /// Only there can a settled card wait before folding: with anything else (prose, a delegate,
    /// or a workflow with nested children) below it, folding later would pull that up the screen
    /// after the reader has moved on to it.
    private func isInTailRun(rawIndex: Int?) -> Bool {
        guard let rawIndex else { return true }
        for idx in (rawIndex + 1)..<rawItems.count {
            let candidate = rawItems[idx]
            if candidate.kind == .thinking && !showThinking { continue }
            if isTopLevelGroupRunMember(at: idx) { continue }
            return false
        }
        return true
    }

    /// Keep a just-settled card on its own below its group, to fold with the rest of its
    /// batch: `foldQuietSeconds` after the run's latest settle, and no later than
    /// `minimumLiveCardSeconds` after the batch's first.
    private func holdOpen(_ rawItemID: String, now: CFTimeInterval) {
        heldOpenSince[rawItemID] = now
        let batchStart = heldBatchStartedAt ?? now
        heldBatchStartedAt = batchStart
        let deadline = min(now + cardQuietSeconds, batchStart + minimumLiveCardSeconds)
        armHeldFoldTimer(after: max(0, deadline - now))
    }

    private func armHeldFoldTimer(after delay: CFTimeInterval) {
        nextHoldToken &+= 1
        let token = nextHoldToken
        heldFoldToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.heldFoldToken == token else { return }
            self.foldHeldOpenCards(sparingRecent: true)
        }
    }

    @discardableResult
    private func applyUpsert(
        _ item: PCodeTranscriptItem,
        insertAt: Int?,
        reveal: Bool
    ) -> Int {
        // A revealed change animates against the rows on screen, so they must be current.
        if reveal { flushPendingProjection() }
        let existingRawIdx = rawItemIndexByID[item.id]
        if isReloadingHistory {
            if let rawIdx = existingRawIdx {
                let prev = rawItems[rawIdx]
                let bumpedRev = (prev.kind == item.kind) ? max(item.revision, prev.revision &+ 1) : item.revision
                noteRawItemsMutation(from: rawIdx)
                rawItems[rawIdx] = PCodeTranscriptItem(
                    id: item.id,
                    payload: item.payload,
                    spacingAfter: item.spacingAfter,
                    revision: bumpedRev,
                    depth: item.depth)
                return rawIdx
            }
            let targetIdx = insertAt.map { min(max(0, $0), rawItems.count) } ?? rawItems.count
            if targetIdx == rawItems.count {
                noteRawItemsMutation(from: rawItems.count)
                rawItems.append(item)
                rawItemIndexByID[item.id] = targetIdx
            } else {
                noteRawItemsMutation(from: targetIdx)
                rawItems.insert(item, at: targetIdx)
                for idx in targetIdx..<rawItems.count {
                    rawItemIndexByID[rawItems[idx].id] = idx
                }
            }
            return targetIdx
        }
        let existingRaw = existingRawIdx.map { rawItems[$0] }
        let wasActiveBefore = existingRaw.map { PCodeToolGrouper.isActive($0) } ?? false
        let isActiveAfter = PCodeToolGrouper.isActive(item)
        let isGroupableItem = PCodeToolGrouper.isGroupable(item) || (existingRaw.map { PCodeToolGrouper.isGroupable($0) } ?? false)

        let now = CACurrentMediaTime()
        if isActiveAfter && !wasActiveBefore {
            activeSinceByRawID[item.id] = now
            // Running again: it no longer waits to fold.
            removeHeldOpen(item.id)
        }
        // A nested call settles in place inside its parent's window: no hold, ghost or pulse.
        let isNested = item.depth > 0
        // A call that settles as a failure keeps its own row (`PCodeToolGrouper.isGroupable`):
        // it folds nowhere, so it has nothing to wait for or animate towards.
        var settlesLive = reveal && isGroupableItem && !isNested && wasActiveBefore && !isActiveAfter
            && PCodeToolGrouper.isGroupable(item)
        let settlesInExpandedGroup = settlesLive && groupTools && isRawItemInExpandedGroup(rawIndex: existingRawIdx)
        var foldingBatchIDs: [String] = []
        if !isActiveAfter {
            activeSinceByRawID.removeValue(forKey: item.id)
            // Keep settled cards readable below a collapsed group pill, then fold them as a
            // batch (`holdOpen`). That only works at the tail: a card with later rows under
            // it folds once its run's deferred settles finish (unless the reader is in it),
            // so those rows move once and at once.
            // When the group is already expanded, the row stays in place at the same depth so
            // it settles immediately with no hold, ghost, or pulse.
            if settlesLive, groupTools, !settlesInExpandedGroup, minimumLiveCardSeconds > 0 {
                let inUse = existingRaw.map(isInUse(rawItem:)) ?? false
                if isInTailRun(rawIndex: existingRawIdx) {
                    holdOpen(item.id, now: now)
                    settlesLive = false
                } else if let rawIdx = existingRawIdx, hasPendingDeferredSibling(forRawIndex: rawIdx) {
                    // Sibling cards in this run are still finishing their running look: hold
                    // briefly so the whole run folds above the prose in one motion.
                    if inUse {
                        holdOpen(item.id, now: now)
                    } else {
                        heldOpenSince[item.id] = now
                        if heldFoldToken == 0 {
                            armHeldFoldTimer(after: max(0.05, minimumRunningLookSeconds))
                        }
                    }
                    settlesLive = false
                } else if let rawIdx = existingRawIdx {
                    // No more deferred siblings in this non-tail run: fold any waiting non-in-use
                    // siblings immediately (even if this card itself is `inUse` and stays open).
                    for heldID in Array(heldOpenIDs) {
                        guard let heldIdx = rawItemIndexByID[heldID],
                              areInSameToolRun(rawIdx, heldIdx),
                              !isInUse(rawItem: rawItems[heldIdx])
                        else { continue }
                        removeHeldOpen(heldID)
                        foldingBatchIDs.append(heldID)
                    }
                    if inUse {
                        holdOpen(item.id, now: now)
                        settlesLive = false
                    } else if !foldingBatchIDs.isEmpty {
                        foldingBatchIDs.append(item.id)
                    }
                    if !foldingBatchIDs.isEmpty {
                        foldingBatchIDs.sort { (rawItemIndexByID[$0] ?? Int.max) < (rawItemIndexByID[$1] ?? Int.max) }
                    }
                } else if inUse {
                    holdOpen(item.id, now: now)
                    settlesLive = false
                }
            }
        }

        // Capture a visual snapshot right before a live active tool/diff (or waiting batch)
        // folds into a collapsed group.
        let foldSnapshot: FoldSnapshot? = if groupTools, !settlesInExpandedGroup {
            if !foldingBatchIDs.isEmpty {
                captureFoldSnapshot(forRawItemIDs: foldingBatchIDs)
            } else if settlesLive {
                captureFoldSnapshot(for: item.id)
            } else {
                nil
            }
        } else {
            nil
        }

        // Update canonical `rawItems`.
        let finalRawIdx: Int
        if let rawIdx = existingRawIdx {
            let prev = rawItems[rawIdx]
            let bumpedRev = (prev.kind == item.kind) ? max(item.revision, prev.revision &+ 1) : item.revision
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = PCodeTranscriptItem(
                id: item.id,
                payload: item.payload,
                spacingAfter: item.spacingAfter,
                revision: bumpedRev,
                depth: item.depth, turnID: item.turnID,
                isMainTurnPrompt: item.isMainTurnPrompt, promptSource: item.promptSource)
            finalRawIdx = rawIdx
        } else {
            let targetIdx = insertAt.map { min(max(0, $0), rawItems.count) } ?? rawItems.count
            if targetIdx == rawItems.count {
                noteRawItemsMutation(from: rawItems.count)
                rawItems.append(item)
                rawItemIndexByID[item.id] = targetIdx
            } else {
                noteRawItemsMutation(from: targetIdx)
                rawItems.insert(item, at: targetIdx)
                // Only rows at or after the insert point move. Nested calls land inside their
                // parent's window near the tail, so this stays cheap where a full rebuild per
                // insert made replaying a sub-agent-heavy history quadratic.
                for idx in targetIdx..<rawItems.count {
                    rawItemIndexByID[rawItems[idx].id] = idx
                }
            }
            finalRawIdx = targetIdx
        }

        // Hidden thinking lives only in `rawItems` until the preference changes.
        if item.kind == .thinking && !showThinking {
            return max(0, items.count - 1)
        }

        // Batched: project once when the batch (or the next non-upsert change) needs it. The
        // fast path below reads display maps that are stale while a projection is pending.
        if projectionBatchDepth > 0 && !reveal {
            projectionPending = true
            return displayIndex(ofRawItemID: item.id)
        }

        // A parent heading nested calls (e.g. a sub-agent) drives both its tucked child
        // spacing and whether its nested group shows a live preview line, so any grouped
        // update must re-project instead of taking the direct in-place fast path.
        let hasRawNestedChildren: Bool = {
            guard groupTools else { return false }
            let parentDepth = rawItems[finalRawIdx].depth
            var next = finalRawIdx + 1
            while next < rawItems.count {
                let candidate = rawItems[next]
                if !showThinking && candidate.kind == .thinking {
                    next += 1
                    continue
                }
                return candidate.depth > parentDepth
            }
            return false
        }()

        // Fast path: ungrouped mode, OR non-groupable item appended at tail / updated in place.
        // Hidden thinking makes display indices differ from raw ones, so positional inserts re-project.
        // Anything folded into a group (a window's nested delegate, say) re-projects, so the
        // group's summary sees the change even while its own row is shown expanded.
        // A new tool-like row can demote the message above it, so it always re-projects.
        // Even before their first nested call, delegates contribute to a sibling heading.
        // A background job starting or settling changes where its stretch lists it
        // (`PCodeToolGrouper.sectionStretches`); its output streaming in does not.
        let listedRowChangedState: Bool = {
            guard groupTools, case .tool(let call, _) = item.payload,
                  call.isDelegate || call.isBackgroundJob
            else { return false }
            return existingRawIdx == nil || wasActiveBefore != isActiveAfter
        }()
        let needsProjection: Bool
        if groupTools, case .tool(let call, _) = item.payload, call.isDelegate {
            needsProjection = true
        } else {
            needsProjection = listedRowChangedState
                || (demoteNotes && existingRawIdx == nil && PCodeNarration.isToolLike(item))
        }
        if !item.hasWorkerPrompt && item.promptSource != "job" &&
            ((!groupTools && !demoteNotes && (insertAt == nil || showThinking))
            || (!isGroupableItem && !hasRawNestedChildren && !needsProjection
                && groupIDByRawItemID[item.id] == nil
                && narrationIDByRawItemID[item.id] == nil
                && (existingRawIdx != nil ? itemIndexByID[item.id] != nil : insertAt == nil))) {
            let updatedItem = rawItems[finalRawIdx]
            return upsertDisplayItemDirectly(updatedItem, insertAt: groupTools ? nil : insertAt, reveal: reveal)
        }

        // Grouped path: re-project and apply minimal diff.
        let revealIDs: Set<String> = (reveal && existingRawIdx == nil) ? [item.id] : []
        let pulseRawID: String? = (settlesLive && !settlesInExpandedGroup && PCodeToolGrouper.isGroupable(item))
            ? item.id
            : foldingBatchIDs.last
        let parentSettledWithChildren = reveal && hasRawNestedChildren && wasActiveBefore && !isActiveAfter
        // If a parent settled before its last running nested child, animate the shift when
        // that child settles and collapses the nested group's 1-line preview.
        let nestedSettledLive = reveal && isNested && wasActiveBefore && !isActiveAfter
        syncProjectedItems(
            revealNewIDs: revealIDs,
            foldSnapshot: foldSnapshot,
            pulseForRawItemID: pulseRawID,
            animateShift: (settlesLive && !settlesInExpandedGroup) || !foldingBatchIDs.isEmpty || parentSettledWithChildren || nestedSettledLive
                // A listed row gliding from the running tail into its section.
                || (reveal && listedRowChangedState && existingRawIdx != nil))
        return itemIndexByID[item.id] ?? (groupIDByRawItemID[item.id].flatMap { itemIndexByID[$0] } ?? max(0, items.count - 1))
    }

    /// Which currently expanded group (`tool-group-...` or `work-group-...`), if any, keeps
    /// `rawItems[rawIndex]` visibly mounted at `depth > 0` when settled, so live settling
    /// keeps the row in place instead of holding/folding.
    private func owningExpandedGroupIDForLiveSettle(rawIndex: Int?) -> String? {
        guard let idx = rawIndex, rawItems.indices.contains(idx), !expandedGroupIDs.isEmpty else {
            return nil
        }
        let item = rawItems[idx]
        guard PCodeToolGrouper.isGroupable(item) else { return nil }
        let runDepth = item.depth
        // Match `PCodeToolGrouper.canGroup(at:)`: a parent heading nested children never joins a group.
        var next = idx + 1
        while next < rawItems.count {
            let candidate = rawItems[next]
            if !showThinking && candidate.kind == .thinking {
                next += 1
                continue
            }
            if candidate.depth > runDepth { return nil }
            break
        }
        var firstID = item.id
        var runMemberIDs: Set<String> = [item.id]
        var scan = idx - 1
        while scan >= 0 {
            let candidate = rawItems[scan]
            if !showThinking && candidate.kind == .thinking {
                scan -= 1
                continue
            }
            guard candidate.depth == runDepth, PCodeToolGrouper.isGroupable(candidate) else { break }
            firstID = candidate.id
            runMemberIDs.insert(candidate.id)
            scan -= 1
        }
        let innerGroupID = "tool-group-\(firstID)"
        if expandedGroupIDs.contains(innerGroupID) {
            let hiddenInCollapsedWorkGroup = runDepth == 0
                && itemIndexByID[innerGroupID] == nil
                && itemIndexByID[firstID] == nil
                && (groupIDByRawItemID[firstID]?.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) == true)
            if !hiddenInCollapsedWorkGroup {
                return innerGroupID
            }
        }
        guard runDepth == 0 else { return nil }
        func owningExpandedWorkGroupID(forRawID rawID: String) -> String? {
            if let owner = groupIDByRawItemID[rawID],
               owner.hasPrefix(PCodeToolGrouper.workGroupIDPrefix),
               expandedGroupIDs.contains(owner)
            {
                return owner
            }
            let displayID = groupIDByRawItemID[rawID] ?? narrationIDByRawItemID[rawID] ?? rawID
            guard let displayIdx = itemIndexByID[displayID],
                  items.indices.contains(displayIdx),
                  items[displayIdx].depth > 0
            else { return nil }
            var walk = displayIdx - 1
            while walk >= 0 {
                if items[walk].depth == 0 {
                    let id = items[walk].id
                    return (id.hasPrefix(PCodeToolGrouper.workGroupIDPrefix) && expandedGroupIDs.contains(id))
                        ? id
                        : nil
                }
                walk -= 1
            }
            return nil
        }
        func runIsInlinedUnderWorkGroup(_ ownerID: String) -> Bool {
            guard itemIndexByID[innerGroupID] == nil,
                  let ownerIdx = itemIndexByID[ownerID],
                  items.indices.contains(ownerIdx),
                  case .toolGroup(let wg) = items[ownerIdx].payload,
                  wg.isWorkGroup
            else { return false }
            if wg.isExpanded {
                // Already expanded: `firstID` is inlined iff it is mounted directly at depth 1.
                guard let firstIdx = itemIndexByID[firstID], items.indices.contains(firstIdx) else {
                    return false
                }
                return items[firstIdx].depth == 1
            }
            // Currently collapsed (about to expand in `toggleToolGroupExpansion`): an expanded
            // work group flattens every inner run, so `firstID`'s run lands at depth 1.
            guard ownerID.hasPrefix(PCodeToolGrouper.digestIDPrefix) else { return true }
            // A digest only inlines its run when it has no inner `.toolGroup` steps and no tool
            // entries outside `runMemberIDs` (otherwise `firstID` + `item` would form a collapsed
            // inner `tool-group-\(firstID)` inside it).
            for step in wg.workSteps {
                switch step {
                case .toolGroup:
                    return false
                case .entry(let entry):
                    if !runMemberIDs.contains(entry.id) { return false }
                case .note, .marker:
                    break
                }
            }
            return true
        }
        if let owner = owningExpandedWorkGroupID(forRawID: firstID),
           firstID == item.id || runIsInlinedUnderWorkGroup(owner)
        {
            return owner
        }
        if firstID == item.id, scan >= 0, rawItems[scan].depth == runDepth {
            return owningExpandedWorkGroupID(forRawID: rawItems[scan].id)
        }
        return nil
    }

    /// True when `rawItems[rawIndex]` belongs to a groupable run whose owning group is currently
    /// expanded, so settling keeps the row visible in place at `depth + 1` instead of folding.
    private func isRawItemInExpandedGroup(rawIndex: Int?) -> Bool {
        owningExpandedGroupIDForLiveSettle(rawIndex: rawIndex) != nil
    }

    private func projectRawItems() -> PCodeToolGrouper.Projection {
        let inputs = PCodeProjectionInputs(
            groupTools: groupTools,
            hideThinking: !showThinking,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: absorbPulseByGroupID,
            heldOpenIDs: tailHeldCommandIDs.isEmpty ? heldOpenIDs : heldOpenIDs.union(tailHeldCommandIDs),
            demoteNotes: demoteNotes,
            expandedNoteIDs: expandedNoteIDs,
            expansion: .init(automatic: autoExpand, collapsed: collapsedGroupIDs),
            listedSectionIDs: listedSectionIDs,
            openEventIDs: toggledEventIDs)
        let unchanged = rawItemsNotedMutationCount == rawItemsMutationCount ? rawItemsUnchangedPrefix : 0
        let projection = incrementalProjector.project(
            rows: rawItems, unchangedPrefixCount: unchanged, inputs: inputs)
        // Intersect across *every* pass, including probes, command holds and pulse retries.
        // Spacing depends on the following row, so compare the seam again too.
        matchingDisplayPrefix = min(matchingDisplayPrefix, max(0, incrementalProjector.reusedItemCount - 1))
        rawItemsMutationCount = 0
        rawItemsNotedMutationCount = 0
        rawItemsUnchangedPrefix = rawItems.count
        return projection
    }

    // MARK: Folding a `Commands` section
    //
    // A `Commands` section over `PCodeToolGrouper.sectionListLimit` folds into one row, and
    // a command that settles later joins that row. Either takes rows that are on display
    // off the screen, so it waits while it would pull answer text on screen upward (the
    // hard rule in "Answers never jump upward") or shut a command the reader has open or
    // selected:
    //
    // - a listed section about to fold stays a list (`listedSectionIDs`), the settling
    //   command filing into it as it always did;
    // - a command about to join an already folded section keeps its row below the rollup
    //   (`tailHeldCommandIDs`), as if still running.
    //
    // Every projection passes through `projectRawItemsHoldingCommandSections`, whatever caused it, and
    // the holds are decided afresh each time from what the projection would do unhindered,
    // so no path folds rows the reader is looking at and nothing stays held by mistake. A
    // section that arrives over the limit (history, a catch-up) has nothing on display
    // and folds.

    /// The commands listed under the heading at `headingIndex`, by ID.
    private func listedCommandIDs(underHeadingAt headingIndex: Int) -> [String] {
        var ids: [String] = []
        var scan = headingIndex + 1
        while scan < items.count {
            let row = items[scan]
            if row.depth > 0 {
                scan += 1
                continue
            }
            guard case .tool(let call, _) = row.payload, call.isBackgroundJob else { break }
            ids.append(row.id)
            scan += 1
        }
        return ids
    }

    /// Whether folding `commandIDs` away, the first row on display being `firstShownID`,
    /// would take something from the reader.
    private func commandFoldDisturbsReader(firstShownID: String, commandIDs: [String]) -> Bool {
        let inUse = commandIDs.contains { id in
            rawItemIndexByID[id].map { isInUse(rawItem: rawItems[$0]) } ?? false
        }
        return inUse || foldWouldMoveVisibleAnswer(firstShownID)
    }

    /// Project `rawItems`, keeping commands that are on display from folding into a `Commands`
    /// section row while that would disturb the reader.
    private func projectRawItemsHoldingCommandSections(
        bypassCommandSectionHolds: Bool = false
    ) -> PCodeToolGrouper.Projection {
        listedSectionIDs.removeAll(keepingCapacity: true)
        tailHeldCommandIDs.removeAll(keepingCapacity: true)
        var projection = projectRawItems()
        guard groupTools, !bypassCommandSectionHolds else { return projection }

        for item in projection.items {
            guard case .toolGroup(let payload) = item.payload,
                  payload.isCommandSection, !payload.isExpanded
            else { continue }
            let shown = payload.entries.map(\.id).filter { itemIndexByID[$0] != nil }
            guard !shown.isEmpty else { continue }
            if let index = itemIndexByID[item.id] {
                // The reader is collapsing a section they opened: theirs to shut.
                if case .toolGroup(let displayed) = items[index].payload, displayed.isExpanded { continue }
                // Already folded: these settled below it and are about to join it.
                for id in shown where commandFoldDisturbsReader(firstShownID: id, commandIDs: [id]) {
                    tailHeldCommandIDs.insert(id)
                }
            } else {
                let headingID = PCodeToolGrouper.commandHeadingID(forSectionID: item.id)
                let firstShownID = itemIndexByID[headingID] != nil ? headingID : shown[0]
                if commandFoldDisturbsReader(firstShownID: firstShownID, commandIDs: shown) {
                    listedSectionIDs.insert(item.id)
                }
            }
        }
        if !listedSectionIDs.isEmpty || !tailHeldCommandIDs.isEmpty {
            projection = projectRawItems()
        }
        return projection
    }

    private var isSectionFoldCheckDeferred: Bool {
        stickyBottom.isLiveScrolling || inLiveResize || isWidthSettling
            || isSettlingBottom || isStreamingAnimationActive
    }

    /// Scrolling can take held commands out of the reader's way with nothing re-projecting,
    /// so look again once this layout pass is over (projecting inside one would re-enter it).
    private func scheduleSectionFoldCheck(after delay: TimeInterval = 0) {
        guard !sectionFoldCheckPending, !listedSectionIDs.isEmpty || !tailHeldCommandIDs.isEmpty else { return }
        sectionFoldCheckPending = true
        let effectiveDelay = (delay > 0 || isSectionFoldCheckDeferred) ? max(delay, 0.15) : 0
        let work: () -> Void = { [weak self] in
            guard let self else { return }
            self.sectionFoldCheckPending = false
            guard !self.isReloadingHistory, self.projectionBatchDepth == 0,
                  !self.listedSectionIDs.isEmpty || !self.tailHeldCommandIDs.isEmpty
            else { return }
            if self.isSectionFoldCheckDeferred {
                self.scheduleSectionFoldCheck(after: 0.15)
                return
            }
            let viewportTop = self.enclosingScrollView?.contentView.bounds.origin.y ?? 0
            var anyCanFold = false
            var anyOnScreen = false
            for sectionID in self.listedSectionIDs {
                let headingID = PCodeToolGrouper.commandHeadingID(forSectionID: sectionID)
                guard let headingIndex = self.itemIndexByID[headingID] else {
                    anyCanFold = true
                    continue
                }
                let commandIDs = self.listedCommandIDs(underHeadingAt: headingIndex)
                if !self.commandFoldDisturbsReader(firstShownID: headingID, commandIDs: commandIDs) {
                    anyCanFold = true
                    let lastID = commandIDs.last ?? headingID
                    if let idx = self.itemIndexByID[lastID],
                       self.layoutEngine.entries.indices.contains(idx),
                       self.layoutEngine.entries[idx].yOffset + self.layoutEngine.entries[idx].height > viewportTop + 0.5
                    {
                        anyOnScreen = true
                    }
                }
            }
            for id in self.tailHeldCommandIDs {
                if !self.commandFoldDisturbsReader(firstShownID: id, commandIDs: [id]) {
                    anyCanFold = true
                    if let idx = self.itemIndexByID[id],
                       self.layoutEngine.entries.indices.contains(idx),
                       self.layoutEngine.entries[idx].yOffset + self.layoutEngine.entries[idx].height > viewportTop + 0.5
                    {
                        anyOnScreen = true
                    }
                }
            }
            guard anyCanFold else { return }
            self.syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: anyOnScreen)
        }
        if effectiveDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// True while a `Commands` section over the limit is kept as a list (for tests).
    func isHoldingSectionFold(id: String) -> Bool { listedSectionIDs.contains(id) }

    /// Fold every held-open card into its group, in one motion: prose is about to stream below
    /// (which must not jump upward seconds later) or the turn ended.
    func flushHeldOpenToolFolds() {
        foldHeldOpenCards(sparingRecent: false)
    }

    /// Fold held-open cards into their group, in one motion. A card the reader has expanded or
    /// selected text in stays, and is looked at again later, rather than vanishing into the
    /// pill under them. With `sparingRecent` (the batch's fold timer ran out), so does one
    /// that settled too recently to have been read.
    private func foldHeldOpenCards(sparingRecent: Bool) {
        heldFoldToken = 0
        guard !heldOpenIDs.isEmpty else {
            heldBatchStartedAt = nil
            return
        }
        flushPendingProjection()
        guard groupTools else {
            heldOpenSince.removeAll(keepingCapacity: false)
            heldBatchStartedAt = nil
            return
        }
        let now = CACurrentMediaTime()
        var foldingIDs: [String] = []
        var sparedSince: [CFTimeInterval] = []
        for (rawItemID, since) in heldOpenSince {
            if let rawIdx = rawItemIndexByID[rawItemID],
               rawItems.indices.contains(rawIdx)
            {
                if isRawItemInExpandedGroup(rawIndex: rawIdx) {
                    heldOpenSince.removeValue(forKey: rawItemID)
                    continue
                }
                if isInUse(rawItem: rawItems[rawIdx]) {
                    continue
                }
                // Folding rows away above answer text on screen would pull it up; the card
                // waits, and folds on a later check once it has scrolled out of view.
                if foldWouldMoveVisibleAnswer(rawItemID) {
                    continue
                }
                // Cards settling within a frame or two of each other still fold together. Off
                // the tail, waiting would only pull up more of what follows.
                if sparingRecent, now - since < cardQuietSeconds - 0.05, isInTailRun(rawIndex: rawIdx) {
                    sparedSince.append(since)
                    continue
                }
            }
            heldOpenSince.removeValue(forKey: rawItemID)
            foldingIDs.append(rawItemID)
        }
        if heldOpenIDs.isEmpty {
            heldBatchStartedAt = nil
        } else if let oldest = sparedSince.min(), let newest = sparedSince.max() {
            // The spared cards are the next batch, on the same terms as any other.
            heldBatchStartedAt = oldest
            let deadline = min(newest + cardQuietSeconds, oldest + minimumLiveCardSeconds)
            armHeldFoldTimer(after: max(0.05, deadline - now))
        } else if minimumLiveCardSeconds > 0 {
            // Cards in use: a new batch of their own, checked again in a while.
            heldBatchStartedAt = now
            armHeldFoldTimer(after: max(0.05, cardQuietSeconds))
        } else {
            heldOpenSince.removeAll(keepingCapacity: false)
            heldBatchStartedAt = nil
        }
        guard !foldingIDs.isEmpty else { return }
        foldingIDs.sort { (rawItemIndexByID[$0] ?? Int.max) < (rawItemIndexByID[$1] ?? Int.max) }
        syncProjectedItems(
            revealNewIDs: [],
            foldSnapshot: captureFoldSnapshot(forRawItemIDs: foldingIDs),
            pulseForRawItemID: foldingIDs.last,
            animateShift: true)
    }

    /// Whether the row drawing `rawItemID` (or any row later in the same work stretch that
    /// would fold or section with it) is on screen with answer text visible below it.
    private func foldWouldMoveVisibleAnswer(_ rawItemID: String) -> Bool {
        guard let scrollView = enclosingScrollView,
              let idx = itemIndexByID[rawItemID],
              layoutEngine.entries.indices.contains(idx)
        else { return false }
        let viewport = scrollView.contentView.bounds
        func rowAboveVisibleAnswer(at rowIdx: Int) -> Bool {
            guard layoutEngine.entries.indices.contains(rowIdx) else { return false }
            let entry = layoutEngine.entries[rowIdx]
            guard entry.yOffset + entry.height > viewport.minY + 0.5 else { return false }
            return answerTextVisible(below: rowIdx, viewportTop: viewport.minY, viewportHeight: viewport.height)
        }
        if rowAboveVisibleAnswer(at: idx) { return true }
        guard (groupTools || demoteNotes), items.indices.contains(idx), items[idx].depth == 0 else { return false }
        var next = idx + 1
        while next < items.count {
            let neighbor = items[next]
            if neighbor.depth > 0 {
                if rowAboveVisibleAnswer(at: next) { return true }
                next += 1
                continue
            }
            let staysInStretch: Bool
            switch neighbor.payload {
            case .tool, .diff, .toolGroup, .narration:
                staysInStretch = true
            case .note(_, let tone):
                staysInStretch = tone.isHeading
            default:
                staysInStretch = narrationIDByRawItemID[neighbor.id] != nil
            }
            guard staysInStretch else { return false }
            if rowAboveVisibleAnswer(at: next) { return true }
            next += 1
        }
        return false
    }

    private func isInUse(rawItem: PCodeTranscriptItem) -> Bool {
        switch rawItem.payload {
        case .tool(_, true), .diff(_, true):
            return true
        default:
            break
        }
        guard let sel = selection, let index = itemIndexByID[rawItem.id] else { return false }
        let low = min(sel.anchor.itemIndex, sel.focus.itemIndex)
        let high = max(sel.anchor.itemIndex, sel.focus.itemIndex)
        return (low...high).contains(index)
    }

    @discardableResult
    private func upsertDisplayItemDirectly(
        _ item: PCodeTranscriptItem,
        insertAt: Int?,
        reveal: Bool
    ) -> Int {
        notifySearchContentWillChange()
        if let existingIdx = itemIndexByID[item.id] {
            let existing = items[existingIdx]
            removeAttributedCache(for: item.id)
            if existing.kind == item.kind {
                // In grouped mode, projection may have assigned this row a stretch's trailing
                // spacing or stacked 0pt gap; preserve that across in-place content updates.
                let spacingAfter = groupTools ? existing.spacingAfter : item.spacingAfter
                items[existingIdx] = PCodeTranscriptItem(
                    id: item.id,
                    payload: item.payload,
                    spacingAfter: spacingAfter,
                    revision: max(item.revision, existing.revision &+ 1),
                    depth: item.depth, turnID: item.turnID,
                    isMainTurnPrompt: item.isMainTurnPrompt, promptSource: item.promptSource)
                layoutEngine.updateSpacingAfter(at: existingIdx, spacingAfter: spacingAfter)
                if mountedViews[item.id] == nil { layoutEngine.markUnmeasured(at: existingIdx) }
            } else {
                if let oldView = mountedViews.removeValue(forKey: item.id) {
                    recycle(oldView)
                }
                appliedStates.removeValue(forKey: item.id)
                items[existingIdx] = item
                layoutEngine.replaceEntry(at: existingIdx, id: item.id, spacingAfter: item.spacingAfter)
            }
            if existing.turnID != item.turnID { rebuildItemIndexMap() }
            syncStackedToolSpacing(around: existingIdx)
            invalidateSearchIndex()
            // Keep model, search and revision current. Only batch visual updates to
            // an existing streaming thought; first paint and settlement are immediate.
            if item.isStreamingThought, existing.isStreamingThought,
               !isPaneOnScreen || (windowActivity == .inactiveVisible && window != nil && reveal) {
                deferredThinkingID = item.id
                if isPaneOnScreen { scheduleThinkingLayout() }
                return existingIdx
            }
            if deferredThinkingID == item.id {
                cancelThinkingLayout()
                deferredThinkingID = nil
            }
            mountViews(in: pcodeClipViewportRect)
            markUnreadIfOverflowedWhilePaused()
            trackRunningState(for: item)
            return existingIdx
        }

        let targetIdx = insertAt.map { min(max(0, $0), items.count) } ?? items.count
        let estHeight = estimatedHeight(for: item)
        if targetIdx == items.count {
            items.append(item)
            indexDisplayItem(item, at: targetIdx)
            layoutEngine.append(id: item.id, height: estHeight, spacingAfter: item.spacingAfter, measured: false)
        } else {
            items.insert(item, at: targetIdx)
            rebuildItemIndexMap()
            layoutEngine.insert(at: targetIdx, id: item.id, height: estHeight, spacingAfter: item.spacingAfter, measured: false)
        }
        syncStackedToolSpacing(around: targetIdx)
        invalidateSearchIndex()

        if reveal {
            enqueueRevealIfNeeded(for: item, estimatedHeight: estHeight)
        }
        if stickyBottom.mode == .userScrolledUp {
            setHasUnreadStreamingContent(true)
        }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
        trackRunningState(for: item)
        return targetIdx
    }

    private static func displayItemsMatch(_ lhs: PCodeTranscriptItem, _ rhs: PCodeTranscriptItem) -> Bool {
        guard lhs.id == rhs.id,
              lhs.kind == rhs.kind,
              lhs.depth == rhs.depth,
              abs(lhs.spacingAfter - rhs.spacingAfter) < 0.001
        else { return false }
        if case .tool(let aCall, let aExp) = lhs.payload, case .tool(let bCall, let bExp) = rhs.payload {
            return aExp == bExp && aCall == bCall
        }
        if case .toolGroup(let a) = lhs.payload, case .toolGroup(let b) = rhs.payload {
            return a == b
        }
        // Projected notes (headings, timeline markers) carry no revision: their text is all they are.
        if case .note(let a, let aTone) = lhs.payload, case .note(let b, let bTone) = rhs.payload,
           aTone.isProjected || bTone.isProjected
        {
            return aTone == bTone && a == b
        }
        if case .narration(let a) = lhs.payload, case .narration(let b) = rhs.payload {
            return a == b
        }
        return lhs.revision == rhs.revision
    }

    private func syncProjectedItems(
        revealNewIDs: Set<String>,
        foldSnapshot: FoldSnapshot?,
        pulseForRawItemID: String? = nil,
        animateShift: Bool = false,
        animateExpandedGroupID: String? = nil,
        settlePresentationToggle: Bool = false,
        isUserToggle: Bool = false,
        bypassCommandSectionHolds: Bool = false,
        inheritSplitWorkGroupOpenState: Bool = false
    ) {
        // `reloadHistory` projects once, when it finishes.
        guard !isReloadingHistory else { return }
        projectionCount &+= 1
        // Any projection (a presentation toggle too) covers batched upserts.
        projectionPending = false
        defer {
            // A peek whose row changed shape (expanded, regrouped, gone) is stale.
            validateRowPeek()
        }
        // When toggling Thinking on (`false -> true`), a single expanded work group, digest,
        // edit/command section, or tool group can split across `.thinking` separators into
        // newly-ID'd trailing groups. Inherit open state onto each newly split group's own ID
        // (unless the reader previously collapsed it) so visible rows don't vanish, while
        // keeping every split group independent for later expand/collapse actions.
        if groupTools && !items.isEmpty && inheritSplitWorkGroupOpenState {
            var directlyVisibleUnderExpandedGroupIDs: Set<String> = []
            var nestedEntriesUnderExpandedWorkGroupIDs: Set<String> = []
            var expandedTopGroupIsWorkGroup: Bool? = nil
            for oldItem in items {
                if oldItem.depth == 0 {
                    if case .toolGroup(let oldPayload) = oldItem.payload,
                       oldPayload.isExpanded
                    {
                        expandedTopGroupIsWorkGroup = oldPayload.isWorkGroup
                    } else {
                        expandedTopGroupIsWorkGroup = nil
                    }
                } else if let isWorkGroup = expandedTopGroupIsWorkGroup {
                    directlyVisibleUnderExpandedGroupIDs.insert(oldItem.id)
                    if isWorkGroup, case .toolGroup(let inner) = oldItem.payload {
                        for entry in inner.entries {
                            nestedEntriesUnderExpandedWorkGroupIDs.insert(entry.id)
                        }
                    }
                }
            }
            if !directlyVisibleUnderExpandedGroupIDs.isEmpty {
                for _ in 0..<2 {
                    let probe = projectRawItems()
                    var inherited = false
                    for projectedItem in probe.items {
                        guard case .toolGroup(let payload) = projectedItem.payload,
                              !payload.isExpanded,
                              !collapsedGroupIDs.contains(projectedItem.id),
                              itemIndexByID[projectedItem.id] == nil
                        else { continue }
                        let shouldInherit: Bool
                        if payload.isWorkGroup {
                            let stepMatch = payload.workSteps.contains { step in
                                switch step {
                                case .note(let id, _, _), .toolGroup(let id, _, _, _, _):
                                    return directlyVisibleUnderExpandedGroupIDs.contains(id)
                                case .entry(let entry):
                                    return directlyVisibleUnderExpandedGroupIDs.contains(entry.id)
                                        || nestedEntriesUnderExpandedWorkGroupIDs.contains(entry.id)
                                case .marker:
                                    return false
                                }
                            }
                            let entryMatch = payload.entries.contains {
                                directlyVisibleUnderExpandedGroupIDs.contains($0.id)
                                    || nestedEntriesUnderExpandedWorkGroupIDs.contains($0.id)
                            }
                            shouldInherit = stepMatch || entryMatch
                        } else {
                            // Covers `isEditSection`, `isCommandSection`, and plain tool groups
                            // whose entries were visibly mounted under an expanded group.
                            shouldInherit = payload.entries.contains {
                                directlyVisibleUnderExpandedGroupIDs.contains($0.id)
                            }
                        }
                        if shouldInherit {
                            expandedGroupIDs.insert(projectedItem.id)
                            inherited = true
                        }
                    }
                    if !inherited { break }
                }
            }
        }

        // First projection to discover target group ID for any absorb pulse.
        var projection = projectRawItemsHoldingCommandSections(bypassCommandSectionHolds: bypassCommandSectionHolds)

        // If a brand-new collapsed work group forms while the reader already has one of its
        // notes, inner tool groups, or visible level-1 tools expanded, auto-open the work group
        // instead of shutting what they were reading. Once the work group already existed,
        // explicit collapses keep it collapsed.
        if groupTools && !items.isEmpty {
            func isRawItemExpanded(_ rawID: String) -> Bool {
                guard let rawIdx = rawItemIndexByID[rawID], rawItems.indices.contains(rawIdx) else {
                    return false
                }
                switch rawItems[rawIdx].payload {
                case .tool(_, true), .diff(_, true): return true
                default: return false
                }
            }
            var autoOpened = false
            for projectedItem in projection.items {
                guard case .toolGroup(let payload) = projectedItem.payload,
                      !payload.isExpanded, !collapsedGroupIDs.contains(projectedItem.id),
                      itemIndexByID[projectedItem.id] == nil
                else { continue }
                if payload.isWorkGroup {
                    let hasExpandedChild = payload.workSteps.contains { step in
                        switch step {
                        case .note(let id, _, _): return expandedNoteIDs.contains(id)
                        case .toolGroup(let id, _, _, _, _): return expandedGroupIDs.contains(id)
                        case .entry(let entry):
                            return (isRawItemExpanded(entry.id) && itemIndexByID[entry.id] != nil)
                                || expandedGroupIDs.contains("tool-group-\(entry.id)")
                        // Its row is in the `Commands` or `Sub-agents` section, not the rollup.
                        case .marker: return false
                        }
                    }
                    if hasExpandedChild {
                        expandedGroupIDs.insert(projectedItem.id)
                        autoOpened = true
                    }
                } else if !payload.isNestedGroup, projectedItem.depth > 0 {
                    // An expanded single-run work group grew a second tool run, materializing
                    // an inner tool group over rows that were already mounted directly at depth 1.
                    let hadVisibleInlinedChild = payload.entries.contains { entry in
                        guard let oldIdx = itemIndexByID[entry.id], items.indices.contains(oldIdx) else {
                            return false
                        }
                        return items[oldIdx].depth == 1
                    }
                    if hadVisibleInlinedChild {
                        expandedGroupIDs.insert(projectedItem.id)
                        autoOpened = true
                    }
                }
            }
            if autoOpened {
                projection = projectRawItemsHoldingCommandSections(bypassCommandSectionHolds: bypassCommandSectionHolds)
            }
        }

        if let pulseRawID = pulseForRawItemID,
           let targetGroupID = projection.groupIDByRawItemID[pulseRawID],
           !expandedGroupIDs.contains(targetGroupID)
        {
            absorbPulseByGroupID[targetGroupID, default: 0] &+= 1
            projection = projectRawItems()
        }

        let oldItems = items
        let oldNarrationMap = narrationIDByRawItemID
        var newItems = projection.items
        let firstHeld = holdTickers(in: &newItems)
        Self.normalizeStackedToolSpacings(&newItems)
        groupIDByRawItemID = projection.groupIDByRawItemID
        narrationIDByRawItemID = projection.narrationIDByRawItemID

        let oldCount = oldItems.count
        let newCount = newItems.count
        // Ticker dwell can change even if projection inputs didn't. Never skip a held row
        // (or its spacing predecessor) on either side of the comparison.
        let stableLimit = firstHeld.map { max(0, $0 - 1) } ?? newCount
        var prefix = min(matchingDisplayPrefix, stableLimit)
        lastSkippedDisplayComparisons = prefix
        #if DEBUG
        if PCodeIncrementalProjector.verifiesAgainstFullProjection {
            for i in 0..<prefix where !Self.displayItemsMatch(oldItems[i], newItems[i]) {
                PCodeIncrementalProjector.recordMismatch("display prefix differs at \(i)")
                prefix = i
                break
            }
        }
        #endif
        while prefix < oldCount && prefix < newCount && Self.displayItemsMatch(oldItems[prefix], newItems[prefix]) {
            prefix += 1
        }
        matchingDisplayPrefix = min(prefix, stableLimit)
        var suffix = 0
        while suffix < (oldCount - prefix) && suffix < (newCount - prefix)
            && Self.displayItemsMatch(oldItems[oldCount - 1 - suffix], newItems[newCount - 1 - suffix])
        {
            suffix += 1
        }

        if prefix + suffix == oldCount && oldCount == newCount {
            return
        }

        // Bulk presentation toggles (`showThinking`, `groupTools`) are not live streaming folds:
        // drop `bottomSlack` so hiding rows never leaves the viewport stranded in blank space,
        // and settle pinned views directly at the true bottom without a multi-screen glide.
        let wasSettling = isSettlingBottom
        if settlePresentationToggle {
            resetBottomSlack()
            if stickyBottom.shouldProgrammaticallyPin {
                isSettlingBottom = true
            }
        }
        defer { isSettlingBottom = wasSettling }

        // Capture where mounted rows are drawn now (frame plus any in-flight shift) so surviving
        // rows can glide smoothly when heights shift.
        var previousRowFrames: [String: CGRect] = [:]
        let shouldAnimateMotion = window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let previousClipOriginY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let previousTotalHeight = layoutEngine.totalHeight
        if shouldAnimateMotion && (animateShift || animateExpandedGroupID != nil) {
            previousRowFrames.reserveCapacity(mountedViews.count)
            for (id, view) in mountedViews {
                previousRowFrames[id] = view.frame.offsetBy(dx: 0, dy: Self.inFlightShift(of: view))
            }
        }

        // Capture selection endpoints by stable item ID so selection never jumps onto wrong rows
        // when items are inserted/removed above it.
        let savedSelectionEndpoints: (anchorID: String, anchorOffset: Int, focusID: String, focusOffset: Int)?
        if let sel = selection,
           oldItems.indices.contains(sel.anchor.itemIndex),
           oldItems.indices.contains(sel.focus.itemIndex)
        {
            savedSelectionEndpoints = (
                oldItems[sel.anchor.itemIndex].id, sel.anchor.utf16Offset,
                oldItems[sel.focus.itemIndex].id, sel.focus.utf16Offset)
        } else {
            savedSelectionEndpoints = nil
        }

        // Capture top-visible anchor when scrolled up so layout mutations above the viewport
        // don't jump visible content. Skip rows removed by this projection (e.g. hidden thinking
        // or newly grouped tools) so the viewport stays anchored on surviving content.
        var savedViewportAnchor: (id: String, offsetFromTop: CGFloat, viewportTop: CGFloat)?
        if !stickyBottom.shouldProgrammaticallyPin,
           let scrollView = enclosingScrollView,
           !layoutEngine.entries.isEmpty
        {
            let viewportTop = scrollView.contentView.bounds.origin.y
            let vis = layoutEngine.visibleRange(in: CGRect(x: 0, y: viewportTop, width: 1, height: max(1, scrollView.contentView.bounds.height)))
            let survivingIDs = Set(newItems.map(\.id))
            var cachedRawByOldNarration: [String: String]?
            func firstSurvivingRaw(forNoteID noteID: String) -> String? {
                if cachedRawByOldNarration == nil {
                    var built: [String: String] = [:]
                    for raw in rawItems {
                        if let mapped = oldNarrationMap[raw.id],
                           built[mapped] == nil,
                           survivingIDs.contains(raw.id)
                        {
                            built[mapped] = raw.id
                        }
                    }
                    cachedRawByOldNarration = built
                }
                return cachedRawByOldNarration?[noteID]
            }
            func survivingAnchorID(for oldItem: PCodeTranscriptItem) -> String? {
                if survivingIDs.contains(oldItem.id) { return oldItem.id }
                if let groupedID = groupIDByRawItemID[oldItem.id], survivingIDs.contains(groupedID) {
                    return groupedID
                }
                if let noteID = narrationIDByRawItemID[oldItem.id], survivingIDs.contains(noteID) {
                    return noteID
                }
                if case .toolGroup(let group) = oldItem.payload {
                    if group.isWorkGroup {
                        for step in group.workSteps {
                            let childID = step.id
                            if survivingIDs.contains(childID) { return childID }
                            if let mappedGroupID = groupIDByRawItemID[childID], survivingIDs.contains(mappedGroupID) {
                                return mappedGroupID
                            }
                            if case .note(let noteID, _, _) = step,
                               let rawAnchor = firstSurvivingRaw(forNoteID: noteID)
                            {
                                return rawAnchor
                            }
                        }
                    }
                    for entry in group.entries where survivingIDs.contains(entry.id) {
                        return entry.id
                    }
                    for entry in group.entries {
                        if let mergedGroupID = groupIDByRawItemID[entry.id], survivingIDs.contains(mergedGroupID) {
                            return mergedGroupID
                        }
                    }
                }
                if case .narration = oldItem.payload {
                    return firstSurvivingRaw(forNoteID: oldItem.id)
                }
                return nil
            }
            let suffixStart = oldCount - suffix
            // For automatic re-projections (settling a job into its section, folding a tool),
            // anchor on visible answer text below the changed range when scrolled up so
            // rows reordering above it can never pull the reader's prose upward.
            if !isUserToggle && !settlePresentationToggle, suffixStart < oldCount {
                for idx in vis where idx >= suffixStart && oldItems.indices.contains(idx) {
                    if Self.isAnswerText(oldItems[idx].kind),
                       let anchorID = survivingAnchorID(for: oldItems[idx])
                    {
                        savedViewportAnchor = (
                            id: anchorID,
                            offsetFromTop: viewportTop - layoutEngine.entries[idx].yOffset,
                            viewportTop: viewportTop)
                        break
                    }
                }
            }
            if savedViewportAnchor == nil {
                for idx in vis where oldItems.indices.contains(idx) {
                    if let anchorID = survivingAnchorID(for: oldItems[idx]) {
                        savedViewportAnchor = (
                            id: anchorID,
                            offsetFromTop: viewportTop - layoutEngine.entries[idx].yOffset,
                            viewportTop: viewportTop)
                        break
                    }
                }
            }
            if savedViewportAnchor == nil {
                for idx in vis.upperBound..<oldItems.count {
                    if let anchorID = survivingAnchorID(for: oldItems[idx]) {
                        savedViewportAnchor = (id: anchorID, offsetFromTop: 0, viewportTop: viewportTop)
                        break
                    }
                }
            }
            if savedViewportAnchor == nil {
                for idx in stride(from: min(vis.lowerBound, oldItems.count) - 1, through: 0, by: -1) {
                    if let anchorID = survivingAnchorID(for: oldItems[idx]) {
                        savedViewportAnchor = (id: anchorID, offsetFromTop: 0, viewportTop: viewportTop)
                        break
                    }
                }
            }
        }

        let oldMid = prefix..<(oldCount - suffix)
        let newMid = prefix..<(newCount - suffix)
        let newMidIDs = Set(newItems[newMid].map(\.id))

        // While pinned to the bottom, a mutation wholly above the viewport shifts every
        // visible suffix row without moving the viewport origin unless we report the shift
        // to `applyDocumentHeight` as `pinnedShiftAbove` (otherwise a shrink turns into
        // `bottomSlack` and pulls visible answer text upward).
        let offscreenPinnedOldSuffixY: CGFloat?
        if stickyBottom.shouldProgrammaticallyPin && !settlePresentationToggle,
           suffix > 0,
           let scrollView = enclosingScrollView,
           layoutEngine.entries.indices.contains(oldCount - suffix)
        {
            let viewportTop = scrollView.contentView.bounds.origin.y
            let aboveViewport: Bool
            if !oldMid.isEmpty, layoutEngine.entries.indices.contains(oldMid.upperBound - 1) {
                let lastOld = layoutEngine.entries[oldMid.upperBound - 1]
                aboveViewport = lastOld.yOffset + lastOld.height <= viewportTop + 0.5
            } else {
                aboveViewport = layoutEngine.entries[oldCount - suffix].yOffset <= viewportTop + 0.5
            }
            offscreenPinnedOldSuffixY = aboveViewport ? layoutEngine.entries[oldCount - suffix].yOffset : nil
        } else {
            offscreenPinnedOldSuffixY = nil
        }

        notifySearchContentWillChange()
        for idx in oldMid {
            let oldID = oldItems[idx].id
            if oldMid.count == newMid.count,
               Self.displayItemsMatch(oldItems[idx], newItems[idx])
            {
                continue
            }
            removeAttributedCache(for: oldID)
            if !newMidIDs.contains(oldID) {
                revealQueue.remove(itemID: oldID)
                accessibilityRowProxies.removeValue(forKey: oldID)
                if let oldView = mountedViews.removeValue(forKey: oldID) {
                    recycle(oldView)
                }
                appliedStates.removeValue(forKey: oldID)
                runningToolIDs.remove(oldID)
            } else {
                appliedStates.removeValue(forKey: oldID)
            }
        }

        var oldLayoutByID: [String: (
            height: CGFloat,
            isMeasured: Bool,
            minHeight: CGFloat,
            kind: PCodeTranscriptItem.Kind
        )] = [:]
        for idx in oldMid where layoutEngine.entries.indices.contains(idx) {
            let old = oldItems[idx]
            let entry = layoutEngine.entries[idx]
            oldLayoutByID[old.id] = (entry.height, entry.isMeasured, entry.minHeight, old.kind)
        }

        if oldMid.count == newMid.count {
            for offset in 0..<newMid.count {
                let idx = prefix + offset
                let oldItem = items[idx]
                let newItem = newItems[idx]
                if Self.displayItemsMatch(oldItem, newItem) {
                    continue
                }
                if oldItem.id == newItem.id && oldItem.kind == newItem.kind {
                    // Only synthetic rows (compared by payload equality, not
                    // revision) bump their revision locally; raw-backed items keep
                    // `newItem.revision` so `rawItems` and `items` never drift and break
                    // minimal prefix/suffix diffing.
                    let nextRevision: UInt64 = newItem.isProjectionOnly
                        ? max(newItem.revision, oldItem.revision &+ 1)
                        : newItem.revision
                    nextDiffWriteIndex = idx
                    items[idx] = PCodeTranscriptItem(
                        id: newItem.id,
                        payload: newItem.payload,
                        spacingAfter: newItem.spacingAfter,
                        revision: nextRevision,
                        depth: newItem.depth,
                        turnID: newItem.turnID,
                        isMainTurnPrompt: newItem.isMainTurnPrompt, promptSource: newItem.promptSource)
                    layoutEngine.updateSpacingAfter(at: idx, spacingAfter: newItem.spacingAfter)
                    if mountedViews[newItem.id] == nil { layoutEngine.markUnmeasured(at: idx) }
                } else {
                    nextDiffWriteIndex = idx
                    items[idx] = newItem
                    if let saved = oldLayoutByID[newItem.id], saved.kind == newItem.kind {
                        layoutEngine.replaceEntry(
                            at: idx,
                            id: newItem.id,
                            height: saved.height,
                            spacingAfter: newItem.spacingAfter,
                            measured: saved.isMeasured,
                            minHeight: saved.minHeight)
                    } else {
                        layoutEngine.replaceEntry(at: idx, id: newItem.id, spacingAfter: newItem.spacingAfter)
                    }
                }
            }
        } else {
            var oldProjectedByID: [String: PCodeTranscriptItem] = [:]
            for idx in oldMid {
                let old = oldItems[idx]
                if old.isProjectionOnly {
                    oldProjectedByID[old.id] = old
                }
            }
            for idx in oldMid.reversed() {
                layoutEngine.remove(at: idx)
            }
            nextDiffWriteIndex = oldMid.lowerBound
            items.replaceSubrange(oldMid, with: newItems[newMid])
            for idx in newMid {
                var it = items[idx]
                if let old = oldProjectedByID[it.id], !Self.displayItemsMatch(old, it) {
                    it = PCodeTranscriptItem(
                        id: it.id,
                        payload: it.payload,
                        spacingAfter: it.spacingAfter,
                        revision: max(it.revision, old.revision &+ 1),
                        depth: it.depth,
                        turnID: it.turnID,
                        isMainTurnPrompt: it.isMainTurnPrompt, promptSource: it.promptSource)
                    nextDiffWriteIndex = idx
                    items[idx] = it
                }
                if let saved = oldLayoutByID[it.id], saved.kind == it.kind {
                    layoutEngine.insert(
                        at: idx,
                        id: it.id,
                        height: saved.height,
                        spacingAfter: it.spacingAfter,
                        measured: saved.isMeasured,
                        minHeight: saved.minHeight)
                } else {
                    layoutEngine.insert(
                        at: idx,
                        id: it.id,
                        height: estimatedHeight(for: it),
                        spacingAfter: it.spacingAfter,
                        measured: false)
                }
            }
        }

        rebuildItemIndexMap()
        invalidateSearchIndex()
        remapSelection(from: savedSelectionEndpoints)

        // Compensate scroll origin when scrolled up and rows above the viewport changed height,
        // or when pinned to the bottom and the replaced slice sits wholly above the viewport.
        if let anchor = savedViewportAnchor,
           let newAnchorIdx = itemIndexByID[anchor.id],
           layoutEngine.entries.indices.contains(newAnchorIdx)
        {
            let desiredTop = layoutEngine.entries[newAnchorIdx].yOffset + anchor.offsetFromTop
            let scrollDelta = desiredTop - anchor.viewportTop
            if abs(scrollDelta) > 0.5 {
                applyDocumentHeight(
                    layoutEngine.totalHeight,
                    scrollOriginDelta: scrollDelta,
                    pinIfNeeded: false,
                    allowSmoothGlide: false)
            }
        } else if let oldSuffixY = offscreenPinnedOldSuffixY,
                  layoutEngine.entries.indices.contains(newCount - suffix)
        {
            let offscreenShift = layoutEngine.entries[newCount - suffix].yOffset - oldSuffixY
            if abs(offscreenShift) > 0.5 {
                applyDocumentHeight(
                    layoutEngine.totalHeight,
                    scrollOriginDelta: 0,
                    pinIfNeeded: true,
                    allowSmoothGlide: !isSettlingBottom,
                    pinnedShiftAbove: offscreenShift)
            }
        }

        for idx in newMid {
            let it = items[idx]
            if case .tool(let call, _) = it.payload, call.isRunning && call.startedAt != nil {
                runningToolIDs.insert(it.id)
            } else {
                runningToolIDs.remove(it.id)
            }
            if revealNewIDs.contains(it.id) {
                enqueueRevealIfNeeded(for: it, estimatedHeight: estimatedHeight(for: it))
            }
        }
        syncLiveRunningTimer()
        if !revealNewIDs.isEmpty && stickyBottom.mode == .userScrolledUp {
            setHasUnreadStreamingContent(true)
        }

        mountViews(in: pcodeClipViewportRect)
        if !settlePresentationToggle {
            markUnreadIfOverflowedWhilePaused()
        }

        // CoreAnimation polish (GPU-only, never mutates layout). Motion is measured on screen:
        // pinned to the bottom, a fold also moves the scroll origin, so document-space deltas
        // would slide rows that never moved and snap the ones that did.
        if shouldAnimateMotion {
            let originShift = (enclosingScrollView?.contentView.bounds.origin.y ?? 0) - previousClipOriginY
            let maxShift = max(400, enclosingScrollView?.contentView.bounds.height ?? 400)
            let tailShift = previousTotalHeight - layoutEngine.totalHeight
            if let snap = foldSnapshot,
               let targetGroupID = snap.targetGroupID ?? snap.rawItemID.flatMap({ groupIDByRawItemID[$0] }),
               let groupView = mountedViews[targetGroupID],
               snap.rawItemID.map({ itemIndexByID[$0] == nil }) ?? true
            {
                // Anchor the clip strictly below the post-collapse group card (shifted by any
                // in-flight/origin offset) so windowed groups that grow on collapse never show
                // collapsing child snapshots bleeding behind their translucent rows.
                let groupStartTop = previousRowFrames[targetGroupID].map { $0.minY + originShift } ?? groupView.frame.minY
                let clipStartTop = groupStartTop + groupView.frame.height
                animateFoldSnapshot(
                    snap,
                    clipStartTop: clipStartTop,
                    groupEndBottom: groupView.frame.maxY,
                    originShift: originShift,
                    tailShift: tailShift,
                    maxShift: maxShift)
            }
            if !previousRowFrames.isEmpty {
                animateVerticalShifts(
                    from: previousRowFrames,
                    originShift: originShift,
                    unchangedAbove: prefix,
                    unchangedFrom: newCount - suffix,
                    tailShift: tailShift,
                    maxShift: maxShift)
            }
            if let expandedID = animateExpandedGroupID,
               let groupIdx = itemIndexByID[expandedID],
               case .toolGroup(let payload) = items[groupIdx].payload,
               payload.isExpanded
            {
                let parentDepth = items[groupIdx].depth
                var childIDs: [String] = []
                var scan = groupIdx + 1
                while scan < items.count && items[scan].depth > parentDepth && childIDs.count < 12 {
                    if !PCodeToolGrouper.isActive(items[scan]) {
                        childIDs.append(items[scan].id)
                    }
                    scan += 1
                }
                animateExpandedGroupChildren(childIDs)
            }
        }
    }

    /// Keep each one-line ticker (a sub-agent row's, a nested group's window) on what it
    /// shows until that has been up for `minimumTickerSeconds`, then let it jump to
    /// whatever is current. A sub-agent can make a dozen calls a second, and a line
    /// rewritten that fast cannot be read; counts and state on the row stay current.
    /// Returns the first row overridden by dwell, if any.
    private func holdTickers(in projected: inout [PCodeTranscriptItem]) -> Int? {
        guard window != nil, minimumTickerSeconds > 0 else {
            tickerDwellByRowID.removeAll(keepingCapacity: false)
            return nil
        }
        var firstHeld: Int?
        let now = CACurrentMediaTime()
        var liveRowIDs: Set<String> = []
        var nextChange: CFTimeInterval?
        for index in projected.indices {
            let row = projected[index]
            let current: String
            switch row.payload {
            case .tool(let call, _):
                guard let ticker = call.nestedSummary?.activeTicker else { continue }
                current = ticker
            case .toolGroup(let group):
                guard group.windowRows == 1, let entry = group.windowEntries.first else { continue }
                current = entry.id
            default:
                continue
            }
            liveRowIDs.insert(row.id)
            guard let dwell = tickerDwellByRowID[row.id] else {
                tickerDwellByRowID[row.id] = TickerDwell(shown: current, since: now)
                continue
            }
            guard dwell.shown != current else { continue }
            let until = dwell.since + minimumTickerSeconds
            guard now < until, let held = Self.row(row, holdingTicker: dwell.shown) else {
                tickerDwellByRowID[row.id] = TickerDwell(shown: current, since: now)
                continue
            }
            if firstHeld == nil { firstHeld = index }
            projected[index] = held
            nextChange = min(nextChange ?? until, until)
        }
        tickerDwellByRowID = tickerDwellByRowID.filter { liveRowIDs.contains($0.key) }
        guard let nextChange else { return nil }
        tickerRefreshToken &+= 1
        let token = tickerRefreshToken
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, nextChange - now)) { [weak self] in
            guard let self, self.tickerRefreshToken == token else { return }
            self.syncProjectedItems(revealNewIDs: [], foldSnapshot: nil)
        }
        return firstHeld
    }

    /// `row` still showing `shown` on its ticker, or nil when it no longer can (the call a
    /// window was showing is gone).
    private static func row(_ row: PCodeTranscriptItem, holdingTicker shown: String) -> PCodeTranscriptItem? {
        switch row.payload {
        case .tool(let call, let isExpanded):
            guard let summary = call.nestedSummary else { return nil }
            return row.withPayload(
                .tool(call.withNestedSummary(summary.withActiveTicker(shown)), isExpanded: isExpanded))
        case .toolGroup(let group):
            guard group.entries.contains(where: { $0.id == shown }) else { return nil }
            return row.withPayload(.toolGroup(group.pinningWindowEntry(shown)))
        default:
            return nil
        }
    }

    private static var collapseAnimationDuration: CFTimeInterval {
        PCodeMotion.scaled(PCodeMotion.foldDuration)
    }

    private func clearActiveFoldGhostLayers() {
        for ghost in activeFoldGhostLayers {
            ghost.sublayers?.forEach { $0.removeAllAnimations() }
            ghost.removeAllAnimations()
            ghost.removeFromSuperlayer()
        }
        activeFoldGhostLayers.removeAll(keepingCapacity: false)
    }

    /// The `transform.translation.y` a row is currently drawn at by an in-flight shift animation.
    private static func inFlightShift(of view: NSView) -> CGFloat {
        guard let value = view.layer?.presentation()?.value(forKeyPath: "transform.translation.y") as? NSNumber
        else { return 0 }
        return CGFloat(value.doubleValue)
    }

    /// Tuck retiring tool row(s) upward behind the group pill's bottom edge without squishing
    /// or floating over the pill. Runs on the exact same duration and curve as
    /// `animateVerticalShifts` so rows below stay glued to the retracting bottom edge.
    private func animateFoldSnapshot(
        _ snap: FoldSnapshot,
        clipStartTop: CGFloat,
        groupEndBottom: CGFloat,
        originShift: CGFloat,
        tailShift: CGFloat,
        maxShift: CGFloat
    ) {
        guard let hostLayer = layer else { return }
        let contentStartTop = snap.originTopY + originShift
        let contentStartBottom = snap.originBottomY + originShift
        let collapseHeight = contentStartBottom - clipStartTop
        guard collapseHeight > 1.0,
              collapseHeight < maxShift,
              abs(tailShift + originShift) < maxShift,
              abs(groupEndBottom - clipStartTop) < maxShift
        else { return }

        let clipLayer = CALayer()
        clipLayer.masksToBounds = true
        clipLayer.anchorPoint = CGPoint(x: 0, y: 0)
        clipLayer.zPosition = -1

        let contentLayer = snap.contentLayer
        let contentLocalStartY = contentStartTop - clipStartTop
        let contentLocalEndY = contentLocalStartY - collapseHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipLayer.position = CGPoint(x: 0, y: groupEndBottom)
        clipLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        contentLayer.position = CGPoint(x: 0, y: contentLocalEndY)
        contentLayer.opacity = 0
        clipLayer.addSublayer(contentLayer)
        hostLayer.insertSublayer(clipLayer, at: 0)
        CATransaction.commit()

        activeFoldGhostLayers.append(clipLayer)

        let duration = Self.collapseAnimationDuration
        let timing = PCodeMotion.easeOutCubic

        let clipBoundsAnim = CABasicAnimation(keyPath: "bounds.size.height")
        clipBoundsAnim.fromValue = collapseHeight
        clipBoundsAnim.toValue = CGFloat(0)
        clipBoundsAnim.duration = duration
        clipBoundsAnim.timingFunction = timing

        let clipPosAnim = CABasicAnimation(keyPath: "position.y")
        clipPosAnim.fromValue = clipStartTop
        clipPosAnim.toValue = groupEndBottom
        clipPosAnim.duration = duration
        clipPosAnim.timingFunction = timing

        let slideUp = CABasicAnimation(keyPath: "position.y")
        slideUp.fromValue = contentLocalStartY
        slideUp.toValue = contentLocalEndY
        slideUp.duration = duration
        slideUp.timingFunction = timing

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(1.0)
        fade.toValue = Float(0.0)
        fade.duration = duration * 0.85
        fade.timingFunction = timing

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            clipLayer.removeFromSuperlayer()
            self?.activeFoldGhostLayers.removeAll { $0 === clipLayer }
        }
        clipLayer.add(clipBoundsAnim, forKey: "pcode.tool.fold.clipHeight")
        if abs(groupEndBottom - clipStartTop) > 0.5 {
            clipLayer.add(clipPosAnim, forKey: "pcode.tool.fold.clipPos")
        }
        contentLayer.add(slideUp, forKey: "pcode.tool.fold.slide")
        contentLayer.add(fade, forKey: "pcode.tool.fold.fade")
        CATransaction.commit()
    }

    /// Slide each mounted row from where it was drawn on screen to its new frame.
    ///
    /// `previousRowFrames` holds each row's old drawn document frame; `originShift` is how far
    /// the scroll origin moved meanwhile. Rows mounted only now (scrolled into view by the
    /// change) have no old Y, so it is inferred: rows before `unchangedAbove` kept their
    /// document Y, and rows from `unchangedFrom` on moved by `tailShift`. Without that, a row
    /// revealed above a fold would sit still while its neighbours slide, overlapping it.
    private func animateVerticalShifts(
        from previousRowFrames: [String: CGRect],
        originShift: CGFloat,
        unchangedAbove: Int,
        unchangedFrom: Int,
        tailShift: CGFloat,
        maxShift: CGFloat
    ) {
        let timing = PCodeMotion.easeOutCubic
        for (id, view) in mountedViews {
            let oldY: CGFloat
            if let known = previousRowFrames[id] {
                oldY = known.minY
            } else if let idx = itemIndexByID[id], idx < unchangedAbove {
                oldY = view.frame.minY
            } else if let idx = itemIndexByID[id], idx >= unchangedFrom {
                oldY = view.frame.minY + tailShift
            } else {
                continue
            }
            let dy = oldY + originShift - view.frame.minY
            guard abs(dy) > 1.0 && abs(dy) < maxShift, let viewLayer = view.layer else {
                // A row that now stays put must not keep sliding toward a stale target.
                view.layer?.removeAnimation(forKey: "pcode.row.shift")
                continue
            }
            let anim = CABasicAnimation(keyPath: "transform.translation.y")
            anim.fromValue = dy
            anim.toValue = 0
            anim.duration = Self.collapseAnimationDuration
            anim.timingFunction = timing
            viewLayer.add(anim, forKey: "pcode.row.shift")
        }
    }

    private func animateExpandedGroupChildren(_ childIDs: [String]) {
        let timing = PCodeMotion.easeOutCubic
        for (idx, childID) in childIDs.prefix(12).enumerated() {
            guard let view = mountedViews[childID], let viewLayer = view.layer else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0

            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = -6.0
            slide.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [fade, slide]
            group.duration = PCodeMotion.scaled(PCodeMotion.chevronDuration)
            group.beginTime = CACurrentMediaTime() + Double(idx) * PCodeMotion.scaled(0.012)
            group.timingFunction = timing
            group.fillMode = .backwards
            viewLayer.add(group, forKey: "pcode.group.childReveal")
        }
    }

    /// Put `item` where the row `oldID` is, in one step: the row changes identity (an edit
    /// preview becoming its call's row) without an instant where it is gone.
    func replaceItem(id oldID: String, with item: PCodeTranscriptItem) {
        flushPendingProjection()
        guard oldID != item.id, let rawIdx = rawItemIndexByID[oldID], rawItemIndexByID[item.id] == nil else {
            upsertItem(item, reveal: false)
            return
        }
        guard groupTools || demoteNotes else {
            let shownSince = activeSinceByRawID[oldID]
            removeItem(id: oldID)
            upsertItem(item, insertAt: rawIdx, reveal: false)
            if PCodeToolGrouper.isActive(item), let shownSince {
                activeSinceByRawID[item.id] = shownSince
            }
            return
        }
        noteRawItemsMutation(from: rawIdx)
        rawItems[rawIdx] = item
        rawItemIndexByID.removeValue(forKey: oldID)
        rawItemIndexByID[item.id] = rawIdx
        if isReloadingHistory { return }
        // The row has been showing all along: its running look counts from the old row's start.
        let shownSince = activeSinceByRawID.removeValue(forKey: oldID)
        if PCodeToolGrouper.isActive(item) {
            activeSinceByRawID[item.id] = shownSince ?? CACurrentMediaTime()
        }
        removeHeldOpen(oldID)
        deferredSettles.removeValue(forKey: oldID)
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
    }

    /// Remove an item by stable `id`, recycling its mounted view and updating layout.
    func removeItem(id: String) {
        if projectionBatchDepth == 0 {
            flushPendingProjection()
        }
        if let rawIdx = rawItemIndexByID.removeValue(forKey: id) {
            noteRawItemsMutation(from: rawIdx)
            rawItems.remove(at: rawIdx)
            for idx in rawIdx..<rawItems.count {
                rawItemIndexByID[rawItems[idx].id] = idx
            }
        }
        if isReloadingHistory { return }
        activeSinceByRawID.removeValue(forKey: id)
        removeHeldOpen(id)
        deferredSettles.removeValue(forKey: id)
        if projectionBatchDepth > 0 {
            projectionPending = true
            return
        }
        if groupTools || demoteNotes {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
            return
        }
        guard let idx = itemIndexByID[id] else { return }
        notifySearchContentWillChange()
        revealQueue.remove(itemID: id)
        removeAttributedCache(for: id)
        accessibilityRowProxies.removeValue(forKey: id)
        if let oldView = mountedViews.removeValue(forKey: id) {
            recycle(oldView)
        }
        appliedStates.removeValue(forKey: id)
        items.remove(at: idx)
        rebuildItemIndexMap()
        layoutEngine.remove(at: idx)
        syncStackedToolSpacing(around: idx)
        invalidateSearchIndex()
        clampSelectionToCurrentItems()
        runningToolIDs.remove(id)
        mountViews(in: pcodeClipViewportRect)
        syncLiveRunningTimer()
        lastNotifiedVisibleTurnID = nil
        updateVisibleTurnIfNeeded()
    }

    /// Start a new turn by appending the user prompt. Pass `forcePin: true` for user-submitted
    /// prompts so the view re-pins to bottom, or `false` when replaying/streaming background turns.
    func beginStreamingTurn(
        prompt: String,
        isSide: Bool = false,
        turnID: String? = nil,
        forcePin: Bool = true,
        reveal: Bool = true,
        isMainTurn: Bool = true,
        label: String = "",
        fromSide: Bool = false,
        promptSource: String = ""
    ) {
        if projectionBatchDepth == 0 || reveal {
            flushPendingProjection()
        }
        finishStreamingMessage(reveal: reveal)
        isTurnStreaming = true
        if isSide { sideTurnOpen = true } else { mainTurnStreaming = true }
        if !isSide && isMainTurn { startAnswerClock(reveal: reveal) }
        lastTurnAnswer = nil
        streamingTurnCounter += 1
        failedTurnTail = nil
        if isMainTurn && !isSide { resumeLivePeekIfHeld() }
        let resolvedSource = promptSource.isEmpty ? (fromSide ? "side" : "") : promptSource
        let resolvedLabel = !label.isEmpty
            ? label
            : (isSide ? "/btw" : PCodeTranscriptItem.promptLabel(forSource: resolvedSource))
        let item = PCodeTranscriptItem(
            id: "stream-turn-\(streamingTurnCounter)-prompt",
            payload: .prompt(label: resolvedLabel, text: prompt, isSide: isSide),
            spacingAfter: 12,
            turnID: turnID,
            isMainTurnPrompt: isMainTurn && !isSide,
            promptSource: resolvedSource)
        if forcePin || (isPaneActive && stickyBottom.mode == .resumingDwell) {
            cancelResumingDwellTimer()
            stickyBottom.pinToBottom(isPaneActive: isPaneActive)
            setHasUnreadStreamingContent(false)
        }
        upsertItem(item, reveal: reveal)
    }

    /// Continue the previous turn in place without duplicating the user's prompt bubble:
    /// appends a lightweight continuation divider carrying the continuation's `turnID`.
    func beginContinuationTurn(
        kind: PCodeContinuationKind,
        turnID: String? = nil,
        forcePin: Bool = true,
        reveal: Bool = true
    ) {
        flushPendingProjection()
        finishStreamingMessage(reveal: reveal)
        isTurnStreaming = true
        mainTurnStreaming = true
        startAnswerClock(reveal: reveal)
        lastTurnAnswer = nil
        streamingTurnCounter += 1
        failedTurnTail = nil
        resumeLivePeekIfHeld()
        let item = PCodeTranscriptItem(
            id: "stream-turn-\(streamingTurnCounter)-continuation",
            payload: .continuation(kind),
            spacingAfter: 10,
            turnID: turnID,
            isMainTurnPrompt: false)
        if forcePin || (isPaneActive && stickyBottom.mode == .resumingDwell) {
            cancelResumingDwellTimer()
            stickyBottom.pinToBottom(isPaneActive: isPaneActive)
            setHasUnreadStreamingContent(false)
        }
        upsertItem(item, reveal: reveal)
    }

    /// Append a complete assistant Markdown message in a single parse pass (used for settled
    /// history replay and non-delta `Message` events instead of streaming settle + reconcile).
    func appendCompleteMessage(id: String, markdown: String, reveal: Bool = true) {
        flushPendingProjection()
        finishStreamingMessage(reveal: reveal)
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let blocks = PCodeTranscriptMarkdown.parseBlocks(markdown)
        let finalItems = Self.streamingItems(from: blocks, messageID: id, copyMarkdown: markdown)
        guard !finalItems.isEmpty else { return }
        if isReloadingHistory {
            for item in finalItems {
                let rawIdx = rawItems.count
                noteRawItemsMutation(from: rawItems.count)
                rawItems.append(item)
                rawItemIndexByID[item.id] = rawIdx
            }
            if let last = finalItems.last {
                lastTurnAnswer = (id, last.id, markdown)
            }
            return
        }
        if reveal { isTurnStreaming = true }
        flushDeferredSettles()
        flushHeldOpenToolFolds()
        notifySearchContentWillChange()
        for item in finalItems {
            let rawIdx = rawItems.count
            noteRawItemsMutation(from: rawItems.count)
            rawItems.append(item)
            rawItemIndexByID[item.id] = rawIdx
            let estHeight = estimatedHeight(for: item)
            let idx = items.count
            items.append(item)
            itemIndexByID[item.id] = idx
            layoutEngine.append(id: item.id, height: estHeight, spacingAfter: item.spacingAfter, measured: false)
            if reveal {
                enqueueRevealIfNeeded(for: item, estimatedHeight: estHeight)
            }
        }
        if let last = finalItems.last {
            lastTurnAnswer = (id, last.id, markdown)
        }
        invalidateSearchIndex()
        if stickyBottom.mode == .userScrolledUp {
            setHasUnreadStreamingContent(true)
        }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
    }

    /// Begin streaming a new assistant Markdown message at the tail of the transcript.
    func beginStreamingMessage(id: String) {
        flushPendingProjection()
        finishStreamingMessage()
        isTurnStreaming = true
        activeStream = ActiveStreamingMessage(
            id: id,
            settler: PCodeMarkdownSettler(),
            emittedBlockCount: 0,
            codeGroupCounter: 0)
    }

    /// Append a token delta to the active streaming message. Only settled top-level blocks
    /// are committed to the layout and reveal queue (zero raw `**bold` snapping).
    func appendStreamingDelta(_ delta: String, reveal: Bool = true) {
        flushPendingProjection()
        guard !delta.isEmpty else { return }
        isTurnStreaming = true
        if activeStream == nil {
            streamingMessageCounter += 1
            beginStreamingMessage(id: "stream-msg-\(streamingMessageCounter)")
        }
        guard var stream = activeStream else { return }
        let settled = stream.settler.append(delta)
        activeStream = stream
        if !settled.isEmpty {
            commitSettledBlocks(settled, reveal: reveal)
        }
    }

    /// Finalize the active streaming message: settle any remaining tail block into the reveal
    /// queue (never abruptly snapping/flushing active reveals), reconcile emitted blocks against
    /// the authoritative final parse, and attach Copy Markdown.
    func finishStreamingMessage(reveal: Bool = true) {
        // Every top-level tool start tries to finish prose. Without a stream this is a
        // no-op: flushing here would re-group the entire transcript per catch-up call.
        guard var stream = activeStream else { return }
        flushPendingProjection()
        let remaining = stream.settler.finish()
        activeStream = stream
        if !remaining.isEmpty {
            commitSettledBlocks(remaining, reveal: reveal)
        }
        guard let finalStream = activeStream else { return }
        // Every prose block of the finished message carries the whole answer's Markdown
        // for right-click "Copy Answer as Markdown". The visible copy icon is attached
        // once per turn when `finishStreamingTurn` completes so intermediate narration
        // before tool calls stays uncluttered.
        // Also reconcile all emitted blocks (prose, tables, code) against the authoritative
        // final parse so a finished message can never stay diverged if incremental settling
        // ever differed from the complete document (e.g. trailing reference definitions).
        let fullMarkdown = finalStream.settler.fullMarkdown
        if !fullMarkdown.isEmpty {
            let finalBlocks = finalStream.settler.lastParsedBlocks
            let finalItems = Self.streamingItems(
                from: finalBlocks,
                messageID: finalStream.id,
                copyMarkdown: fullMarkdown)
            let emittedCount = finalStream.emittedBlockCount
            let commonCount = min(emittedCount, finalItems.count)
            var mutatedContent = false
            var mutatedStructure = false
            func markContentMutation() {
                if !mutatedContent {
                    notifySearchContentWillChange()
                    mutatedContent = true
                }
            }
            func applyUpdate(
                rawIdx: Int?,
                displayIdx: Int?,
                expected: PCodeTranscriptItem,
                useExpectedSpacing: Bool
            ) {
                if let rawIdx {
                    let cur = rawItems[rawIdx]
                    noteRawItemsMutation(from: rawIdx)
                    rawItems[rawIdx] = PCodeTranscriptItem(
                        id: expected.id,
                        payload: Self.reconciledPayload(expected: expected.payload, existing: cur.payload),
                        spacingAfter: useExpectedSpacing ? expected.spacingAfter : cur.spacingAfter,
                        revision: cur.revision &+ 1,
                        depth: cur.depth,
                        turnID: cur.turnID)
                }
                if let displayIdx {
                    let cur = items[displayIdx]
                    items[displayIdx] = PCodeTranscriptItem(
                        id: expected.id,
                        payload: Self.reconciledPayload(expected: expected.payload, existing: cur.payload),
                        spacingAfter: useExpectedSpacing ? expected.spacingAfter : cur.spacingAfter,
                        revision: cur.revision &+ 1,
                        depth: cur.depth,
                        turnID: cur.turnID)
                }
            }

            var touchedDemotedRow = false
            for blockIndex in 0..<commonCount {
                let expected = finalItems[blockIndex]
                let itemID = expected.id
                let rawIdx = rawItemIndexByID[itemID]
                let idx = itemIndexByID[itemID]
                guard let existing = idx.map({ items[$0] }) ?? rawIdx.map({ rawItems[$0] }) else { continue }

                switch Self.streamingReconcileDiff(existing: existing, expected: expected) {
                case .identical:
                    continue
                case .proseMetadataOnly:
                    if narrationIDByRawItemID[itemID] != nil { touchedDemotedRow = true }
                    applyUpdate(rawIdx: rawIdx, displayIdx: idx, expected: expected, useExpectedSpacing: false)
                case .contentChanged:
                    markContentMutation()
                    if narrationIDByRawItemID[itemID] != nil { touchedDemotedRow = true }
                    removeAttributedCache(for: itemID)
                    applyUpdate(rawIdx: rawIdx, displayIdx: idx, expected: expected, useExpectedSpacing: true)
                    if let idx {
                        layoutEngine.replaceEntry(at: idx, id: itemID, spacingAfter: expected.spacingAfter)
                    }
                }
            }

            if finalItems.count < emittedCount {
                markContentMutation()
                mutatedStructure = true
                for blockIndex in (finalItems.count..<emittedCount).reversed() {
                    let itemID = Self.streamingItemID(messageID: finalStream.id, blockIndex: blockIndex)
                    if narrationIDByRawItemID[itemID] != nil { touchedDemotedRow = true }
                    revealQueue.remove(itemID: itemID)
                    removeAttributedCache(for: itemID)
                    accessibilityRowProxies.removeValue(forKey: itemID)
                    if let oldView = mountedViews.removeValue(forKey: itemID) {
                        recycle(oldView)
                    }
                    appliedStates.removeValue(forKey: itemID)
                    if let rawIdx = rawItems.lastIndex(where: { $0.id == itemID }) {
                        noteRawItemsMutation(from: rawIdx)
                        rawItems.remove(at: rawIdx)
                    }
                    if let idx = items.lastIndex(where: { $0.id == itemID }) {
                        items.remove(at: idx)
                        layoutEngine.remove(at: idx)
                    }
                }
            } else if finalItems.count > emittedCount {
                assertionFailure("finishStreamingMessage expected settler.finish() to emit all remaining blocks")
            }

            if mutatedStructure {
                rebuildRawItemIndexMap()
                rebuildItemIndexMap()
            }
            if touchedDemotedRow {
                syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
            }
            if mutatedContent {
                invalidateSearchIndex()
                clampSelectionToCurrentItems()
            }
            if !finalItems.isEmpty {
                let lastItemID = Self.streamingItemID(messageID: finalStream.id, blockIndex: finalItems.count - 1)
                lastTurnAnswer = (finalStream.id, lastItemID, fullMarkdown)
            }
        }
        activeStream = nil
        mountViews(in: pcodeClipViewportRect)
    }

    private enum StreamingReconcileDiff {
        case identical
        case proseMetadataOnly
        case contentChanged
    }

    private static func streamingReconcileDiff(
        existing: PCodeTranscriptItem,
        expected: PCodeTranscriptItem
    ) -> StreamingReconcileDiff {
        let spacingMatches = abs(existing.spacingAfter - expected.spacingAfter) < 0.001
        switch (existing.payload, expected.payload) {
        case (
            .prose(let m1, let r1, let c1, _, let i1, let q1),
            .prose(let m2, let r2, let c2, _, let i2, let q2)
        ):
            guard m1 == m2 && r1 == r2 && i1 == i2 && spacingMatches else {
                return .contentChanged
            }
            return (c1 == c2 && q1 == q2) ? .identical : .proseMetadataOnly
        case (
            .codeBlock(let l1, let c1, let f1, let h1, let g1, let i1),
            .codeBlock(let l2, let c2, let f2, let h2, let g2, let i2)
        ):
            return (l1 == l2 && c1 == c2 && f1 == f2 && h1 == h2 && g1 == g2 && i1 == i2 && spacingMatches)
                ? .identical
                : .contentChanged
        case (.table(let t1), .table(let t2)):
            return (t1 == t2 && spacingMatches) ? .identical : .contentChanged
        default:
            return .contentChanged
        }
    }

    private static func reconciledPayload(
        expected: PCodeTranscriptItem.Payload,
        existing: PCodeTranscriptItem.Payload
    ) -> PCodeTranscriptItem.Payload {
        if case .prose(let md, let refDefs, let copyMD, _, let indent, let quoteCopy) = expected,
           case .prose(_, _, _, let existingShowCopy, _, _) = existing
        {
            return .prose(
                markdown: md,
                referenceDefinitions: refDefs,
                copyMarkdown: copyMD,
                showCopyButton: existingShowCopy,
                indent: indent,
                quoteCopyText: quoteCopy)
        }
        return expected
    }

    nonisolated private static func streamingItem(
        for block: PCodeMarkdownBlock,
        messageID: String,
        blockIndex: Int,
        copyMarkdown: String?,
        codeGroupCounter: inout Int,
        activeCodeGroupID: inout String?
    ) -> PCodeTranscriptItem {
        let itemID = streamingItemID(messageID: messageID, blockIndex: blockIndex)
        switch block {
        case .prose(let proseMD, let refDefs, let indent, let quoteCopyText):
            activeCodeGroupID = nil
            return PCodeTranscriptItem(
                id: itemID,
                payload: .prose(
                    markdown: proseMD,
                    referenceDefinitions: refDefs,
                    copyMarkdown: copyMarkdown,
                    indent: indent,
                    quoteCopyText: quoteCopyText),
                spacingAfter: PCodeTranscriptMarkdown.rowSpacingAfter(block))
        case .codeBlock(let lang, let code, let fullCode, let chunkIdx, let totalChunks, let indent):
            if chunkIdx == 0 {
                activeCodeGroupID = "\(messageID)-code-\(codeGroupCounter)"
                codeGroupCounter += 1
            }
            let isLastChunk = (chunkIdx == totalChunks - 1)
            return PCodeTranscriptItem(
                id: itemID,
                payload: .codeBlock(
                    language: lang,
                    code: code,
                    fullCopyCode: fullCode,
                    showHeader: chunkIdx == 0,
                    groupID: totalChunks > 1 ? activeCodeGroupID : nil,
                    indent: indent),
                spacingAfter: isLastChunk ? 10 : 0)
        case .table(let table):
            activeCodeGroupID = nil
            return PCodeTranscriptItem(
                id: itemID,
                payload: .table(table),
                spacingAfter: 10)
        }
    }

    nonisolated static func streamingItems(
        from blocks: [PCodeMarkdownBlock],
        messageID: String,
        copyMarkdown: String
    ) -> [PCodeTranscriptItem] {
        var result: [PCodeTranscriptItem] = []
        result.reserveCapacity(blocks.count)
        var codeGroupCounter = 0
        var activeCodeGroupID: String? = nil
        for (blockIndex, block) in blocks.enumerated() {
            if blockIndex > 0, let before = PCodeTranscriptMarkdown.rowSpacingBefore(block) {
                let prev = result[result.count - 1]
                result[result.count - 1] = prev.withSpacingAfter(max(prev.spacingAfter, before))
            }
            result.append(streamingItem(
                for: block,
                messageID: messageID,
                blockIndex: blockIndex,
                copyMarkdown: copyMarkdown,
                codeGroupCounter: &codeGroupCounter,
                activeCodeGroupID: &activeCodeGroupID))
        }
        return result
    }

    nonisolated static func streamingItemID(messageID: String, blockIndex: Int) -> String {
        "\(messageID)-b\(blockIndex)"
    }

    /// Raise a committed row's `spacingAfter` to at least `spacing` (raw item, visible item
    /// and layout engine together).
    private func raiseSpacingAfter(ofItemID id: String, to spacing: CGFloat) {
        if let rawIdx = rawItemIndexByID[id], rawItems[rawIdx].spacingAfter < spacing {
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = rawItems[rawIdx].withSpacingAfter(spacing)
        }
        if let idx = itemIndexByID[id], items[idx].spacingAfter < spacing {
            items[idx] = items[idx].withSpacingAfter(spacing)
            layoutEngine.updateSpacingAfter(at: idx, spacingAfter: spacing)
        }
    }

    private func commitSettledBlocks(_ blocks: [PCodeMarkdownBlock], reveal: Bool) {
        guard var stream = activeStream, !blocks.isEmpty else { return }
        // Rows above settle into their final height before prose lands below them: a row
        // still held in its running look (with a live output line) or a held-open fold
        // would otherwise shrink under the answer moments later and pull it upward.
        flushDeferredSettles()
        flushHeldOpenToolFolds()
        var appended: [PCodeTranscriptItem] = []
        appended.reserveCapacity(blocks.count)

        for block in blocks {
            let subIdx = stream.emittedBlockCount
            stream.emittedBlockCount += 1
            // Mirrors `flatten`: a heading pulls the previous row of the message further away.
            // Only rows below that row (the heading itself) move, so settled text never jumps.
            if subIdx > 0, let before = PCodeTranscriptMarkdown.rowSpacingBefore(block) {
                if let prev = appended.last {
                    appended[appended.count - 1] = prev.withSpacingAfter(max(prev.spacingAfter, before))
                } else {
                    raiseSpacingAfter(
                        ofItemID: Self.streamingItemID(messageID: stream.id, blockIndex: subIdx - 1), to: before)
                }
            }

            appended.append(Self.streamingItem(
                for: block,
                messageID: stream.id,
                blockIndex: subIdx,
                copyMarkdown: nil,
                codeGroupCounter: &stream.codeGroupCounter,
                activeCodeGroupID: &stream.activeCodeGroupID))
        }

        activeStream = stream
        notifySearchContentWillChange()
        for item in appended {
            let rawIdx = rawItems.count
            noteRawItemsMutation(from: rawItems.count)
            rawItems.append(item)
            rawItemIndexByID[item.id] = rawIdx
            let estHeight = estimatedHeight(for: item)
            let idx = items.count
            items.append(item)
            itemIndexByID[item.id] = idx
            layoutEngine.append(id: item.id, height: estHeight, spacingAfter: item.spacingAfter, measured: false)
            if reveal {
                enqueueRevealIfNeeded(for: item, estimatedHeight: estHeight)
            }
        }
        invalidateSearchIndex()
        if stickyBottom.mode == .userScrolledUp {
            setHasUnreadStreamingContent(true)
        }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
    }

    private func applyRevealEffect(to textView: PCodeTextKit2BlockView?) {
        guard let textView else { return }
        if textView.revealEffect != revealEffect { textView.revealEffect = revealEffect }
        if textView.revealEffectParams != revealEffectParams { textView.revealEffectParams = revealEffectParams }
    }

    private func syncRevealEffectState() {
        revealQueue.updateFeatherMargin(PCodeRevealEffectRenderer.settleWidth(revealEffect, revealEffectParams))
        for rowView in mountedViews.values {
            applyRevealEffect(to: rowView.primaryTextView)
        }
    }

    private func enqueueRevealIfNeeded(for item: PCodeTranscriptItem, estimatedHeight: CGFloat) {
        guard window != nil,
              isPaneActive,
              paceMode != .off,
              stickyBottom.mode != .pausedAway,
              stickyBottom.mode != .resumingDwell
        else { return }
        // With no turn streaming, a row the reader is not following and cannot see would only
        // reveal later, when they scroll to it.
        guard followsLiveOutput || stickyBottom.mode == .pinnedToBottom || isRevealRowInView(item.id)
        else { return }
        let style: PCodeRevealQueue.Style
        switch paceMode {
        case .off:
            return
        case .rows:
            style = .curtain
        case .typed:
            // Ghostty Smooth parity: ink-sweep for prose, curtain for code/tables/tools/diffs/prompts.
            style = (item.kind == .prose) ? .inkSweep : .curtain
        }
        let initialExtent: CGFloat = (style == .inkSweep)
            ? max(120, CGFloat(item.plainText.count) * 7.5)
            : max(20, estimatedHeight)
        revealQueue.enqueue(
            itemID: item.id,
            style: style,
            targetExtent: initialExtent,
            featherMargin: PCodeRevealEffectRenderer.settleWidth(revealEffect, revealEffectParams))
        ensureDisplayLinkRunning()
    }

    /// Append a tool card to the live stream (settling any preceding open assistant message).
    func appendStreamingToolCall(_ call: PCodePeekToolCall) {
        finishStreamingMessage()
        isTurnStreaming = true
        let item = PCodeTranscriptItem(
            id: "stream-turn-\(streamingTurnCounter)-tool-\(call.id)-\(rawItems.count)",
            payload: .tool(call, isExpanded: false),
            spacingAfter: 4)
        upsertItem(item, reveal: true)
    }

    /// Change one displayed row's trailing gap in place. A bottom row with no raw item of its
    /// own (a group) keeps the gap on the last raw item, so regrouping doesn't lose it.
    private func setSpacingAfter(_ spacing: CGFloat, ofItemID id: String) {
        guard let index = itemIndexByID[id] else { return }
        let isBottom = index == items.count - 1
        if let rawIdx = rawItemIndexByID[id] ?? (isBottom ? rawItems.indices.last : nil) {
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = rawItems[rawIdx].withSpacingAfter(spacing)
        }
        items[index] = items[index].withSpacingAfter(spacing)
        layoutEngine.updateSpacingAfter(at: index, spacingAfter: spacing)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Add a pcode note. Notes that follow a failed turn straight away (a sign-in, its link,
    /// its outcome) are part of that turn's story, so they join its block: the turn's closing
    /// gap moves below the newest note instead of splitting the block in two. Only the bottom
    /// row changes, so nothing above it moves.
    func upsertNote(_ item: PCodeTranscriptItem, reveal: Bool) {
        flushPendingProjection()
        if isReloadingHistory {
            if let tail = failedTurnTail,
               rawItems.last?.id == tail.id,
               rawItemIndexByID[item.id] == nil
            {
                let lastIdx = rawItems.count - 1
                noteRawItemsMutation(from: lastIdx)
                rawItems[lastIdx] = rawItems[lastIdx].withSpacingAfter(tail.spacingAfter)
                failedTurnTail = (id: item.id, spacingAfter: item.spacingAfter)
                upsertItem(item.withSpacingAfter(Self.turnEndSpacing), reveal: reveal)
                return
            }
            upsertItem(item, reveal: reveal)
            return
        }
        guard let tail = failedTurnTail,
              items.last?.id == tail.id,
              itemIndexByID[item.id] == nil
        else {
            upsertItem(item, reveal: reveal)
            return
        }
        setSpacingAfter(tail.spacingAfter, ofItemID: tail.id)
        failedTurnTail = (id: item.id, spacingAfter: item.spacingAfter)
        upsertItem(item.withSpacingAfter(Self.turnEndSpacing), reveal: reveal)
    }

    /// Calm the error notes of a failure a later retry got past (an expired sign-in, once
    /// signed in again and retried): still there to read, no longer shouting. Only the colour
    /// changes, never the text or font, so the rows keep their height and the answer below
    /// them stays put.
    func markErrorNotesResolved(_ ids: [String]) {
        flushPendingProjection()
        for id in ids {
            guard let rawIdx = rawItemIndexByID[id],
                  case .note(let text, .error) = rawItems[rawIdx].payload
            else { continue }
            upsertItem(rawItems[rawIdx].withPayload(.note(text: text, tone: .resolvedError)), reveal: false)
        }
    }

    /// Finalize the current streaming turn with its terminal status.
    func finishStreamingTurn(
        status: PCodePeekTurn.Status,
        reveal: Bool = true,
        suppressStatusBadge: Bool = false
    ) {
        flushPendingProjection()
        flushDeferredSettles()
        flushHeldOpenToolFolds()
        finishStreamingMessage(reveal: reveal)
        // The turn's closing rows still arrive as part of it.
        defer {
            let wasSide = sideTurnOpen
            if sideTurnOpen { sideTurnOpen = false } else { mainTurnStreaming = false }
            isTurnStreaming = mainTurnStreaming
            if !wasSide {
                if status == .complete, !isReloadingHistory { installAnswerHeading(live: reveal) }
                answerStartedAt = nil
            }
            if !followsLiveOutput { completeUnseenRevealsUnlessFollowing() }
        }
        let answer = lastTurnAnswer
        lastTurnAnswer = nil
        if isReloadingHistory {
            if status != .complete {
                if !suppressStatusBadge {
                    let item = PCodeTranscriptItem(
                        id: "stream-turn-\(streamingTurnCounter)-status-\(rawItems.count)",
                        payload: .status(status),
                        spacingAfter: 22)
                    upsertItem(item, reveal: reveal)
                } else if let lastRawIdx = rawItems.indices.last {
                    let last = rawItems[lastRawIdx]
                    failedTurnTail = (id: last.id, spacingAfter: last.spacingAfter)
                    noteRawItemsMutation(from: lastRawIdx)
                    rawItems[lastRawIdx] = last.withSpacingAfter(Self.turnEndSpacing)
                }
            } else {
                if let answer,
                   let lastRawIdx = rawItems.indices.last,
                   rawItems[lastRawIdx].id == answer.lastItemID
                {
                    if case .prose(let md, let refDefs, let copyMD, _, let indent, nil) = rawItems[lastRawIdx].payload,
                       indent.quoteDepth == 0
                    {
                        noteRawItemsMutation(from: lastRawIdx)
                        rawItems[lastRawIdx] = PCodeTranscriptItem(
                            id: answer.lastItemID,
                            payload: .prose(
                                markdown: md,
                                referenceDefinitions: refDefs,
                                copyMarkdown: copyMD ?? answer.fullMarkdown,
                                showCopyButton: true,
                                indent: indent,
                                quoteCopyText: nil),
                            spacingAfter: 28,
                            revision: rawItems[lastRawIdx].revision &+ 1,
                            depth: rawItems[lastRawIdx].depth,
                            turnID: rawItems[lastRawIdx].turnID)
                        return
                    } else {
                        noteRawItemsMutation(from: lastRawIdx)
                        rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(4)
                        let actionsItem = PCodeTranscriptItem(
                            id: "\(answer.messageID)-actions",
                            payload: .answerActions(copyMarkdown: answer.fullMarkdown),
                            spacingAfter: 28)
                        let rawIdx = rawItems.count
                        noteRawItemsMutation(from: rawItems.count)
                        rawItems.append(actionsItem)
                        rawItemIndexByID[actionsItem.id] = rawIdx
                        return
                    }
                }
                if let lastRawIdx = rawItems.indices.last {
                    noteRawItemsMutation(from: lastRawIdx)
                    rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(28)
                }
            }
            return
        }
        if status != .complete {
            if !suppressStatusBadge {
                let item = PCodeTranscriptItem(
                    id: "stream-turn-\(streamingTurnCounter)-status-\(rawItems.count)",
                    payload: .status(status),
                    spacingAfter: 22)
                upsertItem(item, reveal: reveal)
            } else if let last = items.last {
                failedTurnTail = (id: last.id, spacingAfter: last.spacingAfter)
                setSpacingAfter(Self.turnEndSpacing, ofItemID: last.id)
            }
        } else {
            if let answer,
               let lastIdx = items.indices.last,
               items[lastIdx].id == answer.lastItemID
            {
                if case .prose(let md, let refDefs, let copyMD, _, let indent, nil) = items[lastIdx].payload,
                   indent.quoteDepth == 0
                {
                    if let lastRawIdx = rawItemIndexByID[answer.lastItemID] {
                        noteRawItemsMutation(from: lastRawIdx)
                        rawItems[lastRawIdx] = PCodeTranscriptItem(
                            id: answer.lastItemID,
                            payload: .prose(
                                markdown: md,
                                referenceDefinitions: refDefs,
                                copyMarkdown: copyMD ?? answer.fullMarkdown,
                                showCopyButton: true,
                                indent: indent,
                                quoteCopyText: nil),
                            spacingAfter: 28,
                            revision: rawItems[lastRawIdx].revision &+ 1,
                            depth: rawItems[lastRawIdx].depth,
                            turnID: rawItems[lastRawIdx].turnID)
                    }
                    items[lastIdx] = PCodeTranscriptItem(
                        id: answer.lastItemID,
                        payload: .prose(
                            markdown: md,
                            referenceDefinitions: refDefs,
                            copyMarkdown: copyMD ?? answer.fullMarkdown,
                            showCopyButton: true,
                            indent: indent,
                            quoteCopyText: nil),
                        spacingAfter: 28,
                        revision: items[lastIdx].revision &+ 1,
                        depth: items[lastIdx].depth,
                        turnID: items[lastIdx].turnID)
                    layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: 28)
                    mountViews(in: pcodeClipViewportRect)
                    return
                } else {
                    if let lastRawIdx = rawItemIndexByID[answer.lastItemID] {
                        noteRawItemsMutation(from: lastRawIdx)
                        rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(4)
                    }
                    items[lastIdx] = items[lastIdx].withSpacingAfter(4)
                    layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: 4)

                    notifySearchContentWillChange()
                    let actionsItem = PCodeTranscriptItem(
                        id: "\(answer.messageID)-actions",
                        payload: .answerActions(copyMarkdown: answer.fullMarkdown),
                        spacingAfter: 28)
                    let rawIdx = rawItems.count
                    noteRawItemsMutation(from: rawItems.count)
                    rawItems.append(actionsItem)
                    rawItemIndexByID[actionsItem.id] = rawIdx
                    let estHeight = estimatedHeight(for: actionsItem)
                    let idx = items.count
                    items.append(actionsItem)
                    itemIndexByID[actionsItem.id] = idx
                    layoutEngine.append(
                        id: actionsItem.id,
                        height: estHeight,
                        spacingAfter: actionsItem.spacingAfter,
                        measured: false)
                    if reveal {
                        enqueueRevealIfNeeded(for: actionsItem, estimatedHeight: estHeight)
                    }
                    invalidateSearchIndex()
                    if stickyBottom.mode == .userScrolledUp {
                        setHasUnreadStreamingContent(true)
                    }
                    mountViews(in: pcodeClipViewportRect)
                    markUnreadIfOverflowedWhilePaused()
                    return
                }
            }
            if let lastIdx = items.indices.last {
                if let lastRawIdx = rawItems.indices.last {
                    noteRawItemsMutation(from: lastRawIdx)
                    rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(28)
                }
                items[lastIdx] = items[lastIdx].withSpacingAfter(28)
                layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: 28)
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }

    /// Re-pin to bottom and scroll immediately. `byReader` (the floating "Jump to bottom"
    /// pill) resumes following even in a paused pane, so the pill doesn't come straight back
    /// with the next row that grows below the fold; programmatic calls leave it `.pausedAway`.
    func scrollToBottomAndPin(byReader: Bool = false) {
        cancelResumingDwellTimer()
        resetSmoothGlide()
        // Jumping after the turn ended must not wake reveals that were waiting below the fold.
        if !followsLiveOutput { completeUnseenReveals() }
        stickyBottom.pinToBottom(isPaneActive: byReader || isPaneActive)
        setHasUnreadStreamingContent(false)
        // Asked for the bottom: the answer on screen, or the result's top, must not stop the jump.
        heldAnswerID = nil
        holdsAtResultTop = false
        answerRevealPending = false
        answerHoldDoneID = PCodeNarration.latestAnswerStart(in: items)?.messageID
        settlingAtTrueBottom {
            applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
            mountViews(in: pcodeClipViewportRect)
        }
        if let clipHeight = enclosingScrollView?.contentView.bounds.height, clipHeight > 0 {
            lastReconciledClipHeight = clipHeight
        }
        if !revealQueue.isEmpty {
            ensureDisplayLinkRunning()
        }
        updateVisibleTurnIfNeeded()
    }

    // MARK: - Answer Hold

    /// Gap kept above a held answer's first line.
    static let answerHoldTopMargin: CGFloat = 12

    // Leave room while streaming too: a held answer must not move when the heading arrives.
    private var answerTopMargin: CGFloat {
        Self.answerHoldTopMargin + (answerHeading != nil || (isTurnStreaming && resultFooterView != nil) ? PCodeAnswerHeading.height : 0)
    }

    /// Scroll origin that puts the row at `index` just below the top of the viewport.
    private func answerTopOriginY(index: Int, in scrollView: NSScrollView) -> CGFloat {
        max(0, layoutEngine.entries[index].yOffset - answerTopMargin) - scrollView.contentInsets.top
    }

    /// Highest origin bottom-following may reach before the turn's answer would scroll above
    /// the viewport, or nil when nothing limits it. An answer whose top is already above the
    /// viewport has been passed, so it never holds.
    private func answerHoldLimit(in scrollView: NSScrollView, pinnedShiftAbove: CGFloat = 0) -> (messageID: String, originY: CGFloat)? {
        guard holdsAtAnswers, (scrollView as? PCodeTranscriptScrollView)?.pausePolicy != .peek,
              let answer = PCodeNarration.latestAnswerStart(in: items),
              answer.messageID != answerHoldDoneID,
              layoutEngine.entries.indices.contains(answer.index)
        else { return nil }
        let limit = answerTopOriginY(index: answer.index, in: scrollView)
        if scrollView.contentView.bounds.origin.y + pinnedShiftAbove > limit + 0.5 {
            answerHoldDoneID = answer.messageID
            return nil
        }
        return (answer.messageID, limit)
    }

    /// Stop following with the answer's top at the top of the viewport. Content still streams
    /// in below it; the "Jump to bottom" pill says so.
    private func holdAtAnswer(_ messageID: String) {
        answerHoldDoneID = messageID
        heldAnswerID = messageID
        cancelResumingDwellTimer()
        resetSmoothGlide()
        stickyBottom.unpinForUserAction()
        setHasUnreadStreamingContent(true)
        if !followsLiveOutput { completeUnseenReveals() }
    }

    /// Resume following once a held answer stops being the answer: a tool call after it made
    /// it narration (folded or not), so the model went back to work below it. Only while the
    /// view still rests where it held; once the reader scrolls, `releaseAnswerHoldForReader`
    /// has made it an ordinary scroll-up that re-pins at the bottom.
    private func resumeFollowingIfHeldAnswerBecameNarration() {
        guard heldAnswerID != nil else { return }
        guard stickyBottom.mode == .userScrolledUp else {
            heldAnswerID = nil
            return
        }
        guard !stickyBottom.isLiveScrolling,
              PCodeNarration.latestAnswerStart(in: items) == nil,
              let scrollView = enclosingScrollView
        else { return }
        heldAnswerID = nil
        stickyBottom.pinToBottom(isPaneActive: isPaneActive)
        guard stickyBottom.mode == .pinnedToBottom else {
            // A background pane stays paused; returning to it dwells, then glides down.
            markUnreadIfOverflowedWhilePaused()
            return
        }
        setHasUnreadStreamingContent(false)
        trimUnreachedBottomSlack(in: scrollView)
        let dist = distanceFromBottom(in: scrollView)
        guard dist > 0.5 else { return }
        if window != nil, followsLiveOutput {
            smoothGlide.startResumeGlide(offset: dist)
            ensureDisplayLinkRunning()
            notifyGlideActiveIfNeeded()
        } else {
            settlingAtTrueBottom {
                applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }

    /// The reader scrolled from a held answer, either way: from here it is an ordinary
    /// scroll-up, re-pinning once they reach the bottom, so a wheel notch down to keep reading
    /// never carries them past the rest of the answer. A reveal still waiting is dropped too.
    private func releaseAnswerHoldForReader() {
        heldAnswerID = nil
        answerRevealPending = false
    }

    /// An external prompt can arrive while an idle Peek is showing the previous answer.
    private func resumeLivePeekIfHeld() {
        guard heldAnswerID != nil || answerRevealPending,
              (enclosingScrollView as? PCodeTranscriptScrollView)?.pausePolicy == .peek else { return }
        openPeek(running: true)
    }

    /// A running Peek is a live tail, not a request to read the answer from the start.
    /// An automatic answer hold can resume, but a reader's own scroll or selection wins.
    func openPeek(running: Bool) {
        guard running else { return revealLatestAnswer() }
        guard stickyBottom.mode != .userScrolledUp || heldAnswerID != nil,
              !stickyBottom.isLiveScrolling, !isDraggingSelection, selection?.isEmpty != false else { return }
        scrollToBottomAndPin()
    }

    /// Bring the latest answer into view for someone glancing at the transcript (Peek): its
    /// first line at the top, so as much of it shows as fits, or simply the bottom when the
    /// whole answer already fits. Waits for the viewport to have a size if it has none yet.
    ///
    /// Runs on the scroll view's next layout, so a view just moved into a differently sized
    /// card (a live pane's transcript shown in Peek) measures against its new size. A view the
    /// reader has scrolled away from the bottom is theirs and stays where it is.
    func revealLatestAnswer() {
        guard stickyBottom.mode == .pinnedToBottom || stickyBottom.mode == .pausedAway else { return }
        answerRevealPending = true
        enclosingScrollView?.needsLayout = true
    }

    /// Run a `revealLatestAnswer` that was waiting for layout; a no-op otherwise.
    func resolvePendingAnswerReveal() {
        if let clipHeight = enclosingScrollView?.contentView.bounds.height, clipHeight > 0 {
            lastReconciledClipHeight = clipHeight
        }
        if newDividerScrollPending { scrollToUnreadContentIfReady() }
        guard answerRevealPending, let scrollView = enclosingScrollView else { return }
        let viewport = unobstructedViewportHeight(in: scrollView)
        guard viewport > 0, bounds.width > 1 else { return }
        answerRevealPending = false
        guard stickyBottom.mode == .pinnedToBottom || stickyBottom.mode == .pausedAway else { return }
        guard let answer = PCodeNarration.latestAnswerStart(in: items),
              layoutEngine.entries.indices.contains(answer.index)
        else {
            scrollToBottomAndPin()
            return
        }
        placeAnswer(answer, in: scrollView, viewport: viewport)
    }

    private func placeAnswer(_ answer: (messageID: String, index: Int), in scrollView: NSScrollView, viewport: CGFloat) {
        finishWidthSettling()
        unpinFromBottom()
        // Twice: mounting replaces estimated heights above the answer with measured ones.
        for _ in 0..<2 {
            scrollClip(toY: answerTopOriginY(index: answer.index, in: scrollView), in: scrollView)
            mountViews(in: pcodeClipViewportRect)
        }
        let answerToEnd = layoutEngine.totalHeight - layoutEngine.entries[answer.index].yOffset
        if answerToEnd + answerTopMargin <= viewport {
            // The whole answer fits: the bottom shows all of it and whatever led up to it.
            // Its top stays on screen there, so it can still hold if it keeps streaming.
            scrollToBottomAndPin()
            answerHoldDoneID = nil
            return
        }
        answerHoldDoneID = answer.messageID
        heldAnswerID = answer.messageID
        setHasUnreadStreamingContent(true)
        updateVisibleTurnIfNeeded()
    }

    // MARK: - "New" Divider

    /// How many of the conversation's own prompts the transcript holds (side questions
    /// and prompts still waiting to be sent aside), for remembering what was seen.
    var mainPromptCount: Int {
        rawItems.reduce(0) { $0 + (Self.isMainPrompt($1) ? 1 : 0) }
    }

    private static func isMainPrompt(_ item: PCodeTranscriptItem) -> Bool {
        if case .prompt(_, _, let isSide) = item.payload { return !isSide }
        return false
    }

    /// Show the "New" divider above the first row past `position` (nil removes it), and
    /// with `scroll` bring it near the top when what is new does not fit on screen.
    /// History loads asynchronously, so the divider resolves again each time one lands
    /// (`revealNewDivider`); a position this transcript cannot place shows nothing.
    func showNewDivider(
        after position: PCodeNewDivider.Position?, scroll: Bool,
        preferAnswer: Bool = false, previous: PCodeTranscriptPosition? = nil
    ) {
        onReturnToPreviousVisibilityChanged?(false)
        preferUnreadAnswer = preferAnswer
        previousReadingPosition = previous
        newDividerPosition = position
        newDividerWantsScroll = scroll && (position != nil || preferAnswer)
        newDividerScrollPending = newDividerWantsScroll
        revealNewDivider()
    }

    /// Place the divider for the rows now loaded and, once, scroll to it. `rescroll`
    /// scrolls again after something else (a host's history redraw) moved to the bottom.
    func revealNewDivider(rescroll: Bool = false) {
        if rescroll, newDividerWantsScroll { newDividerScrollPending = true }
        newDividerItemID = nil
        if let position = newDividerPosition,
           let index = PCodeNewDivider.firstNewIndex(isPrompt: rawItems.map(Self.isMainPrompt), seen: position) {
            newDividerItemID = rawItems[index].id
        }
        positionNewDivider()
        scrollToUnreadContentIfReady()
    }

    private func scrollToUnreadContentIfReady() {
        guard newDividerScrollPending, let scrollView = enclosingScrollView else { return }
        let viewport = unobstructedViewportHeight(in: scrollView)
        // Wait until the scroll view has laid out before consuming the one-shot scroll.
        guard viewport > 0, bounds.width > 1 else { return }
        if preferUnreadAnswer, !isTurnStreaming,
           let answer = PCodeNarration.latestAnswerStart(in: items),
           layoutEngine.entries.indices.contains(answer.index),
           answer.index >= (newDividerRowIndex() ?? 0) {
            newDividerScrollPending = false
            placeAnswer(answer, in: scrollView, viewport: viewport)
            let top = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
            onReturnToPreviousVisibilityChanged?((previousReadingY() ?? top) < top - 14)
            return
        }
        guard let y = newDividerY() else { return }
        newDividerScrollPending = false
        guard PCodeNewDivider.shouldScrollToDivider(
            dividerY: y, contentHeight: layoutEngine.totalHeight, viewportHeight: viewport) else { return }
        scrollToPreviousOrDivider(in: scrollView, usePrevious: false)
    }

    // A cold reopen may only have the persisted prompt boundary, not a live viewport.
    private func previousReadingY() -> CGFloat? {
        if case .turn(let id, let offset) = previousReadingPosition,
           let match = taggedTurnIndices.first(where: { $0.turnID == id }),
           layoutEngine.entries.indices.contains(match.index) {
            return layoutEngine.entries[match.index].yOffset + offset
        }
        return dividerOriginY
    }

    private var dividerOriginY: CGFloat? { newDividerY().map { $0 - 14 } }

    func returnToPreviousPosition() {
        newDividerScrollPending = false
        newDividerWantsScroll = false
        onReturnToPreviousVisibilityChanged?(false)
        if let scrollView = enclosingScrollView { scrollToPreviousOrDivider(in: scrollView, usePrevious: true) }
    }

    private func scrollToPreviousOrDivider(in scrollView: NSScrollView, usePrevious: Bool) {
        unpinFromBottom()
        // Twice: mounting replaces estimated heights above the target with measured ones.
        for _ in 0..<2 {
            guard let target = usePrevious ? previousReadingY() : dividerOriginY else { break }
            scrollClip(toY: target - scrollView.contentInsets.top, in: scrollView)
            mountViews(in: pcodeClipViewportRect)
        }
        refreshJumpToBottomVisibility()
        updateVisibleTurnIfNeeded()
    }

    /// The displayed row the divider sits above: the first new row, or the group/note it folded into.
    private func newDividerRowIndex() -> Int? {
        guard let id = newDividerItemID else { return nil }
        let index = itemIndexByID[id]
            ?? groupIDByRawItemID[id].flatMap { itemIndexByID[$0] }
            ?? narrationIDByRawItemID[id].flatMap { itemIndexByID[$0] }
        guard let index, index > 0, layoutEngine.entries.indices.contains(index) else { return nil }
        return index
    }

    /// The divider's line, centred in the gap above its row.
    private func newDividerY() -> CGFloat? {
        guard let index = newDividerRowIndex() else { return nil }
        let row = layoutEngine.entries[index]
        let previous = layoutEngine.entries[index - 1]
        let gap = max(0, row.yOffset - (previous.yOffset + previous.height))
        let reserved = row.id == answerHeadingID ? PCodeAnswerHeading.height : 0
        return row.yOffset - reserved - max(0, gap - reserved) / 2
    }

    /// Redraw the nesting guides for the mounted rows. Cheap when nothing on screen is
    /// nested (the usual case): one pass over the mounted range.
    private func updateNestingGuides() {
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let range = lastMountedRange.clamped(to: 0..<items.count)
        let guides = layoutEngine.entries.count != items.count
            ? []
            : nestingGuides(around: range, column: columnMetrics(forAvailableWidth: availableWidth))
        guard guides != shownNestingGuides || nestingGuideAppearance != appearanceGeneration else { return }
        shownNestingGuides = guides
        nestingGuideAppearance = appearanceGeneration
        if guides.isEmpty {
            nestingGuideLayer?.isHidden = true
            return
        }
        let guideLayer: CAShapeLayer
        if let existing = nestingGuideLayer {
            guideLayer = existing
        } else {
            guideLayer = CAShapeLayer()
            guideLayer.fillColor = nil
            guideLayer.lineWidth = PCodeNestingGuides.lineWidth
            guideLayer.lineCap = .round
            guideLayer.lineJoin = .round
            // Under the rows: a guide passes beside them and meets an expanded card's edge.
            guideLayer.zPosition = -1
            guideLayer.actions = ["path": NSNull(), "hidden": NSNull(), "strokeColor": NSNull()]
            layer?.addSublayer(guideLayer)
            nestingGuideLayer = guideLayer
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guideLayer.contentsScale = window?.backingScaleFactor ?? layoutEngine.backingScale
        guideLayer.path = PCodeNestingGuides.path(for: guides)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guideLayer.strokeColor = PCodeToolRowHeader.nestingGuideColor(theme).cgColor
        }
        guideLayer.isHidden = false
        CATransaction.commit()
    }

    // MARK: - Live turn and result footers

    /// Space the layout keeps below the last row when there is no footer.
    private static let baseBottomPadding: CGFloat = 16
    private var answerStartedAt: TimeInterval?
    private var answerHeadingID: String?
    private(set) var answerHeading: NSHostingView<PCodeAnswerHeading>?
    private var answerTint: NSView?

    private func startAnswerClock(reveal: Bool) {
        guard !isReloadingHistory else { return }
        clearAnswerHeading()
        answerStartedAt = reveal ? CACurrentMediaTime() : nil
    }

    private func clearAnswerHeading(duringReset: Bool = false) {
        guard answerHeading != nil else { return }
        let index = answerHeadingID.flatMap { itemIndexByID[$0] }
        let compensate = !duringReset && headingAboveViewport() && !stickyBottom.shouldProgrammaticallyPin
        answerHeading?.removeFromSuperview()
        answerTint?.removeFromSuperview()
        answerHeading = nil
        answerTint = nil
        answerHeadingID = nil
        guard !duringReset else { return }
        layoutEngine.setAnswerHeader(before: nil, height: 0)
        if compensate, let scroll = enclosingScrollView {
            scrollClip(toY: scroll.contentView.bounds.minY - PCodeAnswerHeading.height, in: scroll)
        } else if let index, index > 0, layoutEngine.entries.indices.contains(index),
                  layoutEngine.entries[index].yOffset < pcodeClipViewportRect.maxY {
            // An incoming turn can start while the reader is still on this answer. Let
            // the normal shrink hold release the gap once the text is safely offscreen.
            let previous = layoutEngine.entries[index - 1]
            heldShrinkIDs.insert(previous.id)
            _ = layoutEngine.updateHeight(at: index - 1, measuredHeight: previous.height + PCodeAnswerHeading.height,
                                          viewportTop: pcodeClipViewportRect.minY, isPinnedToBottom: false)
        }
    }

    private func installAnswerHeading(live: Bool, duringReset: Bool = false) {
        guard resultFooterView != nil, answerHeading == nil, !isTurnStreaming,
              let answer = PCodeNarration.latestAnswerStart(in: items),
              let last = items.last(where: { PCodeNarration.messageID(for: $0) == answer.messageID })
        else { return }
        // Only the final message gets copy actions. Don't label a partial replay as an answer.
        switch last.payload {
        case .answerActions, .prose(_, _, _, true, _, _): break
        default: return
        }
        guard let prompt = items[..<answer.index].last(where: {
            $0.kind == .prompt && $0.isMainTurnPrompt
        }), case .prompt(_, let text, false) = prompt.payload, !text.isEmpty else { return }
        let elapsed = answerStartedAt.map { PCodeComposerStatus.formatElapsed(CACurrentMediaTime() - $0) }
        let heading = NSHostingView(rootView: PCodeAnswerHeading(prompt: text, elapsed: elapsed, theme: theme))
        heading.sizingOptions = []
        let tint = NSView()
        tint.wantsLayer = true
        tint.layer?.cornerRadius = 10
        answerTint = tint
        answerHeading = heading
        answerHeadingID = items[answer.index].id
        addSubview(tint, positioned: .below, relativeTo: nil)
        addSubview(heading)
        let height = PCodeAnswerHeading.height
        layoutEngine.setAnswerHeader(before: answer.index, height: height)
        guard !duringReset else { return } // The reset applies the full layout once.
        let delta: CGFloat
        if heldAnswerID == answer.messageID, let scroll = enclosingScrollView {
            delta = answerTopOriginY(index: answer.index, in: scroll) - scroll.contentView.bounds.minY
        } else {
            delta = headingAboveViewport() ? height : 0
        }
        applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: delta,
                            pinIfNeeded: stickyBottom.shouldProgrammaticallyPin, pinnedShiftAbove: height)
        mountViews(in: pcodeClipViewportRect)
        if live, window != nil, isPaneActive, (heldAnswerID != nil || stickyBottom.shouldProgrammaticallyPin),
           (enclosingScrollView as? PCodeTranscriptScrollView)?.isContentVisible == true,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for view in [heading as NSView, tint] {
                view.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    view.animator().alphaValue = 1
                }
            }
        }
    }

    private func headingAboveViewport() -> Bool {
        guard let id = answerHeadingID, let index = itemIndexByID[id], layoutEngine.entries.indices.contains(index) else { return false }
        return layoutEngine.entries[index].yOffset - PCodeAnswerHeading.height <= pcodeClipViewportRect.minY
    }

    private func positionAnswerHeading() {
        guard let heading = answerHeading, let tint = answerTint, let id = answerHeadingID,
              let index = itemIndexByID[id], layoutEngine.entries.indices.contains(index) else { return }
        let column = columnMetrics(forAvailableWidth: max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0))
        let y = layoutEngine.entries[index].yOffset - PCodeAnswerHeading.height
        heading.frame = CGRect(x: column.originX, y: y, width: column.proseWidth, height: PCodeAnswerHeading.height)
        if heading.rootView.theme != theme {
            heading.rootView = PCodeAnswerHeading(prompt: heading.rootView.prompt, elapsed: heading.rootView.elapsed, theme: theme)
        }
        tint.layer?.backgroundColor = theme.accent.withAlphaComponent(theme.isDark ? 0.06 : 0.04).cgColor
        tint.frame = CGRect(x: column.originX - 8, y: y, width: column.proseWidth + 16,
                            height: max(0, layoutEngine.totalHeight - Self.baseBottomPadding - y))
    }

    /// Gap between the last row and the footer.
    private static let resultFooterGap: CGFloat = 10

    /// The session's result (`dev/session-display.md`), drawn below the last row and scrolled
    /// with the transcript. It is laid out in the layout engine's bottom padding, so every
    /// pin, hold and height rule treats it as content below the answer: it never sits above
    /// answer text, and so can never move that text by changing on its own.
    private(set) var resultFooterView: NSView?
    private(set) var resultFooterHeight: CGFloat = 0

    /// The phase and elapsed time change in place, never changing the scroll range.
    static let turnPhaseHeight: CGFloat = 28
    private(set) var turnPhaseView: NSView?
    private var footerHeight: CGFloat { turnPhaseView == nil ? resultFooterHeight : Self.turnPhaseHeight }

    func setTurnPhaseView(_ view: NSView?) {
        guard turnPhaseView !== view else { return }
        turnPhaseView?.removeFromSuperview()
        turnPhaseView = view
        turnPhaseScreenFloor = nil
        if let view { addSubview(view) }
        // A result can finish measuring before the turn change reaches us, or vice versa.
        // Keep measuring it, but only ever show and reserve space for one footer.
        resultFooterView?.isHidden = view != nil
        holdsAtResultTop = view == nil && resultFooterHeight > 0
        updateFooterLayout()
    }

    func installResultFooter(_ view: NSView) {
        guard resultFooterView !== view else { return }
        resultFooterView?.removeFromSuperview()
        resultFooterView = view
        view.isHidden = turnPhaseView != nil
        addSubview(view)
        installAnswerHeading(live: false)
        positionResultFooter()
    }

    func removeResultFooter() {
        guard resultFooterView != nil else { return }
        setResultFooterHeight(0)
        resultFooterView?.removeFromSuperview()
        resultFooterView = nil
        clearAnswerHeading()
    }

    /// The footer's content height changed (0 hides it). A reader following the bottom
    /// follows it, short of the answer hold; a reader anywhere else stays where they are.
    func setResultFooterHeight(_ height: CGFloat) {
        let height = layoutEngine.roundToPixel(max(0, height))
        guard abs(height - resultFooterHeight) > 0.5 else { return }
        // A result arriving is read from its top: following stops there (`holdAtResultTop`).
        if resultFooterHeight == 0 && height > 0 { holdsAtResultTop = true }
        if height == 0 { holdsAtResultTop = false }
        resultFooterHeight = height
        if turnPhaseView == nil { updateFooterLayout() }
    }

    private func updateFooterLayout() {
        let height = footerHeight
        layoutEngine.setBottomPadding(
            Self.baseBottomPadding + (height > 0 ? height + Self.resultFooterGap : 0))
        applyDocumentHeight(
            layoutEngine.totalHeight, scrollOriginDelta: 0,
            pinIfNeeded: stickyBottom.shouldProgrammaticallyPin, allowSmoothGlide: false)
        holdAtResultTopIfNeeded()
        positionResultFooter()
    }

    /// The result that just landed has not yet been read past its top.
    private var holdsAtResultTop = false

    /// Where the result's top edge sits in the document.
    private var resultFooterTopY: CGFloat {
        layoutEngine.totalHeight - Self.baseBottomPadding - resultFooterHeight
    }

    /// A reader following the bottom when the result lands stops with the result's top near
    /// the top of the viewport, as at an answer, instead of being carried to its end. A
    /// result that fits below what is on screen shows whole and nothing stops.
    private func holdAtResultTopIfNeeded() {
        guard holdsAtResultTop, resultFooterHeight > 0, let scrollView = enclosingScrollView else { return }
        guard stickyBottom.shouldProgrammaticallyPin else {
            // The reader took over (scrolled, or the answer hold stopped short): theirs now.
            holdsAtResultTop = false
            return
        }
        let limit = resultFooterTopY - scrollView.contentInsets.top - Self.answerHoldTopMargin
        guard scrollView.contentView.bounds.origin.y > limit + 0.5 else { return }
        holdsAtResultTop = false
        cancelResumingDwellTimer()
        resetSmoothGlide()
        stickyBottom.unpinForUserAction()
        scrollClip(toY: limit, in: scrollView)
        mountViews(in: pcodeClipViewportRect)
        refreshJumpToBottomVisibility()
    }

    private func positionResultFooter() {
        positionAnswerHeading()
        guard turnPhaseView != nil || resultFooterView != nil else { return }
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let column = columnMetrics(forAvailableWidth: availableWidth)
        // One point tall while empty, so SwiftUI still lays it out and reports a height.
        let frame = CGRect(
            x: column.originX,
            y: layoutEngine.totalHeight - Self.baseBottomPadding - footerHeight,
            width: column.proseWidth,
            height: max(footerHeight, 1))
        if let footer = turnPhaseView {
            let phaseFrame = CGRect(
                x: frame.minX, y: nextTurnPhaseY(), width: frame.width, height: Self.turnPhaseHeight)
            if footer.frame != phaseFrame { footer.frame = phaseFrame }
        }
        if let footer = resultFooterView, footer.frame != frame { footer.frame = frame }
    }

    /// Where the live turn's phase line sits: it follows the answer like prose, so it only
    /// ever moves down on screen.
    ///
    /// - A shrink above it while following the bottom (a command settling, a section folding)
    ///   holds the scroll origin with `bottomSlack`; the phase stays at the bottom of that
    ///   slack rather than jumping up into it, and later growth fills the gap above it first.
    /// - Growth while a glide is catching up would push it below the viewport until the glide
    ///   brought it back; it waits at its resting spot instead, as long as that keeps clear
    ///   of the last row; a bigger chunk carries it down with the rows.
    /// - Whatever else moves the rows (a row shrinking mid-glide, which the slack can't hold;
    ///   a pane in the background, whose viewport stays frozen), it never goes higher on
    ///   screen than it last was (`turnPhaseScreenFloor`), as long as it stays in view. Rows
    ///   carrying it into the bottom padding can so leave it up to that padding low for the
    ///   rest of the turn, which beats bobbing. The reader scrolling or resizing lets it go.
    private func nextTurnPhaseY() -> CGFloat {
        let height = Self.turnPhaseHeight
        let atEnd = layoutEngine.totalHeight + bottomSlack - Self.baseBottomPadding - height
        guard let scrollView = enclosingScrollView else {
            turnPhaseScreenFloor = nil
            return atEnd
        }
        let clip = scrollView.contentView.bounds
        let bottomInset = scrollView.contentInsets.bottom
        let viewportBottom = clip.maxY - bottomInset
        let restY = viewportBottom - Self.baseBottomPadding - height
        var y = atEnd
        if stickyBottom.shouldProgrammaticallyPin {
            let lastRowBottom = layoutEngine.totalHeight - Self.baseBottomPadding - height - Self.resultFooterGap
            let clearOfRows = lastRowBottom + Self.turnPhaseMinimumGap
            // Wait where it rests once the glide lands, so landing (or a shrink resetting the
            // slack mid-glide) never lifts it.
            y = min(atEnd, max(restY, clearOfRows))
        }
        // The reader scrolling or resizing (the composer too) moves everything: start afresh.
        let readerMoved = stickyBottom.mode == .userScrolledUp || stickyBottom.isLiveScrolling
            || inLiveResize || isWidthSettling
        if readerMoved {
            turnPhaseScreenFloor = nil
            return y
        }
        if let floor = turnPhaseScreenFloor, abs(floor.clipSize.height - clip.height) < 0.5,
           abs(floor.clipSize.width - clip.width) < 0.5, abs(floor.bottomInset - bottomInset) < 0.5
        {
            // Moving down (clear of the rows) always wins; held, it stays in view and in the
            // document.
            let held = min(clip.minY + floor.y, viewportBottom - height, frame.height - height)
            y = max(y, held)
        }
        // Out of view it has no spot on screen to keep: coming back, it rests where it would.
        let recorded = y + height > viewportBottom + 0.5 ? min(y, restY) : y
        turnPhaseScreenFloor = (recorded - clip.minY, clip.size, bottomInset)
        return y
    }

    /// The phase line's last offset from the top of the viewport, while it may not rise.
    private var turnPhaseScreenFloor: (y: CGFloat, clipSize: CGSize, bottomInset: CGFloat)?

    /// Least gap kept between the last row and the phase while it waits for a glide.
    private static let turnPhaseMinimumGap: CGFloat = 2

    private func positionNewDivider() {
        positionResultFooter()
        guard let y = newDividerY() else {
            newDividerView?.isHidden = true
            return
        }
        let divider: PCodeNewDividerView
        if let existing = newDividerView {
            divider = existing
        } else {
            divider = PCodeNewDividerView()
            newDividerView = divider
        }
        // Above the rows, which mount and recycle beneath it.
        if divider.superview !== self || subviews.last !== divider {
            addSubview(divider, positioned: .above, relativeTo: nil)
        }
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let column = columnMetrics(forAvailableWidth: availableWidth)
        divider.apply(theme: theme)
        let height = PCodeNewDividerView.height
        let frame = CGRect(
            x: column.originX, y: layoutEngine.roundToPixel(y - height / 2),
            width: column.proseWidth, height: height)
        if divider.frame != frame { divider.frame = frame }
        divider.isHidden = false
    }

    private func scrollClip(toY targetY: CGFloat, in scrollView: NSScrollView) {
        let clipHeight = scrollView.contentView.bounds.height
        let maxOriginY = PCodeStickyBottomState.bottomOriginY(
            documentHeight: max(frame.size.height, layoutEngine.totalHeight),
            clipHeight: clipHeight,
            topInset: scrollView.contentInsets.top,
            bottomInset: scrollView.contentInsets.bottom)
        let minOriginY = -scrollView.contentInsets.top
        let clampedY = min(max(minOriginY, targetY), maxOriginY)
        finishWidthSettling()
        isApplyingDocumentHeight = true
        scrollView.contentView.scroll(to: CGPoint(x: scrollView.contentView.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastClipOriginY = scrollView.contentView.bounds.origin.y
        isApplyingDocumentHeight = false
    }

    /// Move the scroll origin by `delta` without it reading as the reader scrolling: the
    /// viewport's top edge moved by that much and the text should stay where it is on screen.
    func shiftScrollOrigin(by delta: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        scrollClip(toY: scrollView.contentView.bounds.origin.y + delta, in: scrollView)
    }

    func navigationPosition(snapshotBottom: Bool = false) -> PCodeTranscriptPosition? {
        guard let scrollView = enclosingScrollView else { return nil }
        if !snapshotBottom && stickyBottom.shouldProgrammaticallyPin { return .bottom }
        guard let id = currentVisibleTurnID(),
              let match = taggedTurnIndices.first(where: { $0.turnID == id }),
              layoutEngine.entries.indices.contains(match.index) else { return nil }
        let top = scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top
        return .turn(id, offset: top - layoutEngine.entries[match.index].yOffset)
    }

    /// Scroll the transcript to the prompt row anchored to `turnID`, unpinning sticky-bottom.
    /// Returns `true` if a matching turn row was found and scrolled to.
    @discardableResult
    func scrollToTurn(_ turnID: String, offset: CGFloat = -12) -> Bool {
        guard !turnID.isEmpty,
              let scrollView = enclosingScrollView,
              let match = taggedTurnIndices.first(where: { $0.turnID == turnID }),
              layoutEngine.entries.indices.contains(match.index)
        else { return false }

        // A jump lands on rows the settle window would mount without their overscan band.
        finishWidthSettling()
        cancelResumingDwellTimer()
        resetSmoothGlide()
        unpinFromBottom()
        // An explicit jump outranks the "New" divider's one-shot scroll still waiting on layout.
        newDividerScrollPending = false
        newDividerWantsScroll = false

        let idx = match.index
        let scrollToY: (CGFloat) -> Void = { targetY in
            let clipHeight = scrollView.contentView.bounds.height
            let maxOriginY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: max(self.frame.size.height, self.layoutEngine.totalHeight),
                clipHeight: clipHeight,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            let minOriginY = -scrollView.contentInsets.top
            let clampedY = min(max(minOriginY, targetY), maxOriginY)
            self.isApplyingDocumentHeight = true
            scrollView.contentView.scroll(to: CGPoint(x: scrollView.contentView.bounds.origin.x, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            self.lastClipOriginY = scrollView.contentView.bounds.origin.y
            self.isApplyingDocumentHeight = false
        }

        let initialY = layoutEngine.entries[idx].yOffset
        scrollToY(initialY - scrollView.contentInsets.top + offset)
        mountViews(in: pcodeClipViewportRect)

        // Refine after mounting replaces estimated heights with measured heights.
        if layoutEngine.entries.indices.contains(idx) {
            let measuredY = layoutEngine.entries[idx].yOffset
            if abs(measuredY - initialY) > 1 {
                scrollToY(measuredY - scrollView.contentInsets.top + offset)
                mountViews(in: pcodeClipViewportRect)
            }
        }

        refreshJumpToBottomVisibility()
        if lastNotifiedVisibleTurnID != turnID {
            lastNotifiedVisibleTurnID = turnID
            onVisibleTurnChanged?(turnID)
        }
        return true
    }

    /// Reveals a tool call row (auto-expanding its collapsed tool group if needed), scrolls it into
    /// the unobstructed viewport, and pulses a brief accent highlight on the mounted row view.
    @discardableResult
    func revealItem(callID: String) -> Bool {
        guard !callID.isEmpty else { return false }
        let prefixed = callID.hasPrefix("call-") ? callID : "call-\(callID)"
        let targetID: String
        if rawItemIndexByID[prefixed] != nil || itemIndexByID[prefixed] != nil {
            targetID = prefixed
        } else if rawItemIndexByID[callID] != nil || itemIndexByID[callID] != nil {
            targetID = callID
        } else {
            return false
        }

        cancelResumingDwellTimer()
        resetSmoothGlide()
        unpinFromBottom()
        newDividerScrollPending = false
        newDividerWantsScroll = false

        // Expand owning tool groups or parent sub-agent rows until the target is mounted: at
        // the deepest a sectioned stretch's rollup, a work group, a tool group and a parent.
        var expansions = 0
        while itemIndexByID[targetID] == nil,
              expansions < 5,
              rawItemIndexByID[targetID] != nil,
              let ownerID = groupIDByRawItemID[targetID]
        {
            if let rawOwnerIdx = rawItemIndexByID[ownerID],
               rawItems.indices.contains(rawOwnerIdx),
               case .tool(let ownerCall, let ownerExpanded) = rawItems[rawOwnerIdx].payload
            {
                guard !ownerExpanded else { break }
                noteRawItemsMutation(from: rawOwnerIdx)
                rawItems[rawOwnerIdx] = PCodeTranscriptItem(
                    id: ownerID,
                    payload: .tool(ownerCall, isExpanded: true),
                    spacingAfter: rawItems[rawOwnerIdx].spacingAfter,
                    revision: rawItems[rawOwnerIdx].revision &+ 1,
                    depth: rawItems[rawOwnerIdx].depth)
                syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
                expansions += 1
            } else if !expandedGroupIDs.contains(ownerID) {
                expandedGroupIDs.insert(ownerID)
                syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
                expansions += 1
            } else {
                break
            }
        }

        guard let index = itemIndexByID[targetID] else { return false }

        scrollItemToVisible(at: index)
        mountViews(in: pcodeClipViewportRect)
        flashHighlightedRow(id: targetID)
        refreshJumpToBottomVisibility()
        return true
    }

    private static let revealFlashLayerName = "pcode.row.revealFlashLayer"

    private static func removeRevealFlashLayers(from view: NSView) {
        view.layer?.sublayers?
            .filter { $0.name == Self.revealFlashLayerName }
            .forEach { $0.removeFromSuperlayer() }
    }

    private func flashHighlightedRow(id: String) {
        guard let rowView = mountedViews[id] else { return }
        rowView.wantsLayer = true
        guard let hostLayer = rowView.layer else { return }
        Self.removeRevealFlashLayers(from: rowView)

        let overlay = CALayer()
        overlay.name = Self.revealFlashLayerName
        overlay.frame = rowView.bounds
        overlay.cornerRadius = hostLayer.cornerRadius > 0 ? hostLayer.cornerRadius : 6
        effectiveAppearance.performAsCurrentDrawingAppearance {
            overlay.backgroundColor = theme.accent.withAlphaComponent(theme.isDark ? 0.24 : 0.16).cgColor
        }
        overlay.zPosition = 50
        overlay.opacity = 0
        hostLayer.addSublayer(overlay)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            overlay.opacity = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                overlay.removeFromSuperlayer()
            }
            return
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            overlay.removeFromSuperlayer()
        }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.0
        anim.duration = PCodeMotion.scaled(0.65)
        anim.timingFunction = PCodeMotion.easeOut
        overlay.add(anim, forKey: "pcode.row.revealFlash")
        CATransaction.commit()
    }

    /// Compute which tagged turn currently owns the visible viewport.
    func currentVisibleTurnID() -> String? {
        guard let scrollView = enclosingScrollView, !taggedTurnIndices.isEmpty else { return nil }
        // When pinned/scrolled to the bottom, always highlight the final turn (even if short).
        if distanceFromBottom(in: scrollView) <= stickyBottom.bottomThreshold {
            return taggedTurnIndices.last?.turnID
        }
        let topInset = scrollView.contentInsets.top
        let probeY = scrollView.contentView.bounds.origin.y + topInset + 40
        var candidate: String?
        for entry in taggedTurnIndices {
            guard layoutEngine.entries.indices.contains(entry.index) else { continue }
            if layoutEngine.entries[entry.index].yOffset <= probeY {
                candidate = entry.turnID
            } else {
                break
            }
        }
        return candidate ?? taggedTurnIndices.first?.turnID
    }

    func updateVisibleTurnIfNeeded() {
        let current = currentVisibleTurnID()
        guard current != lastNotifiedVisibleTurnID else { return }
        lastNotifiedVisibleTurnID = current
        onVisibleTurnChanged?(current)
    }

    /// An inactive window can show live text without laying out a growing TextKit
    /// paragraph for every token. Don't move the deadline as more tokens arrive.
    private func scheduleThinkingLayout() {
        guard thinkingLayoutWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.thinkingLayoutWork = nil
            self.flushThinkingLayout()
        }
        thinkingLayoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func cancelThinkingLayout() {
        thinkingLayoutWork?.cancel()
        thinkingLayoutWork = nil
    }

    private func flushThinkingLayout() {
        guard isPaneOnScreen, let id = deferredThinkingID else { return }
        cancelThinkingLayout()
        deferredThinkingID = nil
        guard itemIndexByID[id] != nil else { return }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
        updateVisibleTurnIfNeeded()
    }

    /// Catch up before `setPaneActive` decides whether new content overflowed the viewport,
    /// including when the pane becomes readable without gaining keyboard focus.
    func setPaneOnScreen(_ visible: Bool) {
        guard visible != isPaneOnScreen else { return }
        isPaneOnScreen = visible
        for case let card as PCodeThinkingCardView in mountedViews.values {
            card.setEnvironmentVisible(visible)
        }
        syncLiveRunningTimer()
        guard visible else {
            cancelThinkingLayout()
            return
        }
        if !runningToolIDs.isEmpty { refreshRunningCards() }
        flushThinkingLayout()
        scheduleOffscreenMeasuring()
    }

    /// Update whether this pane is currently focused and visible to the user.
    /// Leaving freezes auto-scrolling in place; returning enters a brief dwell before gently
    /// resuming if unread content accumulated below the fold.
    /// `forcePause` pauses a pane that the reader manually re-pinned while inactive when its
    /// visibility or coverage worsens (e.g. window minimized/occluded, view hidden, or covered).
    func setPaneActive(_ active: Bool, forcePause: Bool = false) {
        if !active {
            let changed = isPaneActive
            isPaneActive = false
            guard changed || forcePause else { return }
            cancelResumingDwellTimer()
            let wasFollowing = (stickyBottom.mode == .pinnedToBottom || stickyBottom.mode == .resumingDwell)
            stickyBottom.didLeavePane()
            completeAllReveals()
            stopDisplayLink()
            if wasFollowing {
                resetSmoothGlide()
                markUnreadIfOverflowedWhilePaused()
                refreshJumpToBottomVisibility()
            }
            return
        }
        guard !isPaneActive else { return }
        isPaneActive = true

        guard stickyBottom.mode == .pausedAway else { return }
        completeAllReveals()
        if isDraggingSelection || stickyBottom.isLiveScrolling || (selection.map { !$0.isEmpty } ?? false) {
            unpinFromBottom()
            return
        }
        let dist = enclosingScrollView.map { contentDistanceFromBottom(in: $0) } ?? 0
        if !hasUnreadStreamingContent || !followsLiveOutput {
            // Nothing new arrived while away; any gap from bottom is purely a viewport resize
            // or rewrap (e.g. opening ⌘J shell or a split), so snap cleanly back without dwelling.
            // What did arrive in a turn that has since finished is not streaming any more
            // either: gliding through it would look like the model writing it again, so land
            // where the glide would have ended (settling still stops at an answer's top).
            _ = stickyBottom.didReturnToPane(distanceFromBottom: 0)
            setHasUnreadStreamingContent(false)
            if dist > 0.5 {
                settlingAtTrueBottom {
                    applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
                    mountViews(in: pcodeClipViewportRect)
                }
            }
            return
        }
        let newMode = stickyBottom.didReturnToPane(distanceFromBottom: dist)
        switch newMode {
        case .pinnedToBottom:
            setHasUnreadStreamingContent(false)
        case .resumingDwell:
            setHasUnreadStreamingContent(true)
            scheduleResumingDwellTimer()
        case .pausedAway, .userScrolledUp:
            refreshJumpToBottomVisibility()
        }
    }

    /// Complete an active return-to-pane dwell immediately and begin a gentle resume glide.
    func completeResumingDwellIfNeeded() {
        cancelResumingDwellTimer()
        guard isPaneActive, stickyBottom.mode == .resumingDwell else { return }
        if isDraggingSelection || stickyBottom.isLiveScrolling || (selection.map { !$0.isEmpty } ?? false) {
            unpinFromBottom()
            return
        }
        stickyBottom.didFinishResumingDwell()
        setHasUnreadStreamingContent(false)
        guard let scrollView = enclosingScrollView else { return }
        // Trim any stale blank slack below the real content before measuring the catch-up distance
        // so the resume glide lands on the last line rather than scrolling into empty space.
        trimUnreachedBottomSlack(in: scrollView)
        let dist = distanceFromBottom(in: scrollView)
        if dist > 0.5 {
            // A turn that finished during the dwell has nothing left to follow: land at once.
            if window != nil, followsLiveOutput {
                smoothGlide.startResumeGlide(offset: dist)
                ensureDisplayLinkRunning()
                notifyGlideActiveIfNeeded()
            } else {
                settlingAtTrueBottom {
                    applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
                    mountViews(in: pcodeClipViewportRect)
                }
            }
        }
    }

    private func scheduleResumingDwellTimer() {
        cancelResumingDwellTimer()
        let duration = max(0, resumingDwellDuration)
        if duration == 0 {
            completeResumingDwellIfNeeded()
            return
        }
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            self?.completeResumingDwellIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        resumingDwellTimer = timer
    }

    private func cancelResumingDwellTimer() {
        resumingDwellTimer?.invalidate()
        resumingDwellTimer = nil
    }

    private func completeAllReveals() {
        guard !revealQueue.isEmpty else { return }
        let updates = revealQueue.completeEntries { _ in true }
        for update in updates {
            guard let rowView = mountedViews[update.itemID] else { continue }
            rowView.primaryTextView?.inkSweepFrontier = nil
            rowView.setCurtainRevealProgress(nil)
        }
    }

    /// Whether any of the row is inside the part of the viewport the reader can see.
    private func isRevealRowInView(_ itemID: String) -> Bool {
        guard let idx = itemIndexByID[itemID], layoutEngine.entries.indices.contains(idx) else { return true }
        let entry = layoutEngine.entries[idx]
        return entry.yOffset < revealVisibleMaxY - 2 && entry.yOffset + entry.height > pcodeClipViewportRect.minY
    }

    /// Finish every queued reveal whose row the reader cannot see, leaving no mask on it.
    private func completeUnseenReveals() {
        guard !revealQueue.isEmpty else { return }
        let updates = revealQueue.completeEntriesMatching { !isRevealRowInView($0.itemID) }
        for update in updates {
            guard let rowView = mountedViews[update.itemID] else { continue }
            rowView.primaryTextView?.inkSweepFrontier = nil
            rowView.setCurtainRevealProgress(nil)
        }
    }

    /// A turn just ended. Reveals still queued below a reader who scrolled up (or is held at
    /// the answer's top) would otherwise wait there and play when they scroll down. A view
    /// following the bottom keeps its queue: the glide in flight brings those rows on screen.
    private func completeUnseenRevealsUnlessFollowing() {
        guard stickyBottom.mode != .pinnedToBottom else { return }
        completeUnseenReveals()
    }

    private func markUnreadIfOverflowedWhilePaused() {
        guard stickyBottom.mode == .pausedAway || stickyBottom.mode == .resumingDwell,
              let scrollView = enclosingScrollView
        else { return }
        if contentDistanceFromBottom(in: scrollView) > stickyBottom.bottomThreshold {
            setHasUnreadStreamingContent(true)
        }
    }

    /// Run `body` (which measures and mounts rows) so a pinned view ends on the content's true
    /// bottom: rows that come out shorter than their estimates leave no blank slack below.
    private func settlingAtTrueBottom(_ body: () -> Void) {
        resetBottomSlack()
        let wasSettling = isSettlingBottom
        isSettlingBottom = true
        defer { isSettlingBottom = wasSettling }
        body()
    }

    /// Run an AppKit `contentInsets` change without its bounds clamping being mistaken for a user scroll.
    func withInsetAdjustmentSuppressed(_ body: () -> Void) {
        let wasApplying = isApplyingDocumentHeight
        isApplyingDocumentHeight = true
        defer { isApplyingDocumentHeight = wasApplying }
        body()
    }

    /// Re-pin to bottom without smooth glide when the bottom dock inset changes.
    func repinToBottomForInsetChange() {
        if let clipHeight = enclosingScrollView?.contentView.bounds.height, clipHeight > 0 {
            lastReconciledClipHeight = clipHeight
        }
        guard stickyBottom.shouldProgrammaticallyPin else { return }
        applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Explicitly unpin sticky-bottom tracking (e.g. Find jump or programmatic scroll-up).
    func unpinFromBottom() {
        heldAnswerID = nil
        cancelResumingDwellTimer()
        resetSmoothGlide()
        stickyBottom.unpinForUserAction()
        if !followsLiveOutput { completeUnseenReveals() }
        refreshJumpToBottomVisibility()
    }

    /// Programmatically update the model-owned selection (e.g. Find or tests).
    func setSelection(_ newSelection: PCodeTranscriptSelection?) {
        selection = newSelection
        updateMountedSelectionHighlights()
    }

    private func setHasUnreadStreamingContent(_ value: Bool) {
        hasUnreadStreamingContent = value
        refreshJumpToBottomVisibility()
    }

    /// Re-evaluate the pill from the current distance and unread state. Cheap: the callback
    /// only fires on a change, so call it after anything that moves the bottom or viewport.
    func refreshJumpToBottomVisibility() {
        let scrollView = enclosingScrollView
        let viewportHeight = unobstructedViewportHeight(in: scrollView)
        let distance = scrollView.map { contentDistanceFromBottom(in: $0) } ?? 0
        let hasScrollableOverflow = scrollView != nil
            && layoutEngine.totalHeight > viewportHeight + stickyBottom.unpinThreshold
        if scrollView != nil,
           hasUnreadStreamingContent,
           !hasScrollableOverflow
               || (stickyBottom.mode != .pausedAway && distance <= stickyBottom.unpinThreshold)
        {
            hasUnreadStreamingContent = false
        }
        // While running, Latest takes over as soon as the phase scrolls out of view.
        // A glide can also put it below the viewport, but the reader is still following.
        let visible: Bool
        if turnPhaseView != nil {
            // The phase sits at the end of any slack (`turnPhaseY`), not of the content.
            let phaseDistance = scrollView.map { distanceFromBottom(in: $0) } ?? 0
            visible = stickyBottom.mode != .pinnedToBottom
                && phaseDistance >= Self.baseBottomPadding + Self.turnPhaseHeight
        } else {
            visible = stickyBottom.showsJumpToBottom(
                hasUnread: hasUnreadStreamingContent,
                distanceFromBottom: distance,
                viewportHeight: viewportHeight,
                currentlyVisible: lastNotifiedJumpToBottomVisible,
                hasScrollableOverflow: hasScrollableOverflow)
        }
        guard visible != lastNotifiedJumpToBottomVisible else { return }
        lastNotifiedJumpToBottomVisible = visible
        onJumpToBottomVisibilityChanged?(visible)
    }

    /// Update typography or theme, invalidating heights while preserving the top-visible scroll anchor.
    func updateAppearance(typography newTypography: PCodeTypographySnapshot, theme newTheme: PCodeTranscriptTheme) {
        let needsRemeasure = newTypography != typography
        let themeChanged = newTheme != theme
        guard needsRemeasure || themeChanged else { return }
        typography = newTypography
        theme = newTheme
        appearanceGeneration &+= 1
        clearAttributedCache()
        let nsAppearance = NSAppearance(named: newTheme.isDark ? .darkAqua : .aqua)
        appearance = nsAppearance
        enclosingScrollView?.appearance = nsAppearance

        if needsRemeasure {
            layoutEngine.invalidateAllMeasurements()
        }
        remountVisibleViews()
    }

    /// Responsive-scrolling hook: AppKit passes the visible rect plus its own overscan band.
    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        if isGlideScrolling || isApplyingDocumentHeight { return }
        if let scrollView = enclosingScrollView,
           abs(scrollView.contentView.bounds.origin.y - lastClipOriginY) > 0.5
        {
            handleBoundsDidChange()
        }
        mountViewsUnlessCovered(in: pcodeEffectivePrepareRect(for: rect))
    }

    func reconcileVirtualizedViewport() {
        guard !isReloadingHistory else { return }
        let viewport = pcodeClipViewportRect
        let unobstructedH = unobstructedViewportHeight(in: enclosingScrollView)
        let targetHeight = max(layoutEngine.totalHeight + bottomSlack, unobstructedH)
        let needsHeightSync = abs(bounds.height - targetHeight) > 0.5
        if viewport.isEmpty && !needsHeightSync { return }
        let visibleRange = layoutEngine.visibleRange(in: viewport)
        let missingVisibleRow = visibleRange.contains { idx in
            items.indices.contains(idx) && mountedViews[items[idx].id] == nil
        }
        if missingVisibleRow || needsHeightSync {
            mountViews(in: viewport)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - lastContentWidth) > 0.5 && newSize.width > 1
        super.setFrameSize(newSize)
        if widthChanged {
            // Rows move sideways on a width change; a peek would be left behind.
            rowPeek.cancel()
            // The first width is a layout, not a rewrap: nothing was measured at another width.
            if lastContentWidth > 1, !items.isEmpty { noteWidthChanged() }
            lastContentWidth = newSize.width
            // Rewrapping is a resize, not streaming: let a pinned view settle at the true bottom
            // without yanking a scrolled-up or paused reader away from their position.
            if stickyBottom.shouldProgrammaticallyPin {
                settlingAtTrueBottom {
                    layoutEngine.invalidateAllMeasurements()
                    remountVisibleViews()
                }
            } else {
                resetBottomSlack()
                layoutEngine.invalidateAllMeasurements()
                remountVisibleViews()
            }
        }
    }

    /// True from a width change until `widthSettleDelay` after the last one. A panel opening or
    /// closing resizes the transcript on every animation frame; until it stops, only the visible
    /// rows are re-laid out (like a live resize) and the overscan band and the background
    /// re-measure of the whole transcript wait, so the animation's frames stay cheap.
    private(set) var isWidthSettling = false
    private var widthSettleWorkItem: DispatchWorkItem?
    static let widthSettleDelay: TimeInterval = 0.25
    private static let settleEndingEventTypes: Set<NSEvent.EventType> = [
        .scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged,
    ]

    private func noteWidthChanged() {
        isWidthSettling = true
        widthSettleWorkItem?.cancel()
        // Off screen it waits: joining a window settles it again (`viewDidMoveToWindow`).
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            self.finishWidthSettling()
        }
        widthSettleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.widthSettleDelay, execute: work)
    }

    /// End the settle window now (normally `widthSettleDelay` after the last width change).
    func finishWidthSettling() {
        widthSettleWorkItem?.cancel()
        widthSettleWorkItem = nil
        guard isWidthSettling else { return }
        isWidthSettling = false
        // Mount the overscan band held back meanwhile. Those rows are off screen, so their new
        // heights move the scroll origin with them (or the bottom, when pinned), and the
        // background measurer starts on the rest.
        mountViews(in: pcodeClipViewportRect)
    }

    /// Drop the slack and forget the last content height, so the next pinned apply lands on the
    /// content's true bottom instead of reading a reload or resize as a streaming shrink.
    private func resetBottomSlack() {
        bottomSlack = 0
        lastAppliedContentHeight = 0
    }

    /// Once the reader scrolls up, trim slack the viewport no longer reaches into, so the
    /// document ends at the content again and scrolling back down re-pins at the last line.
    /// Only blank space below the viewport is removed, so nothing on screen moves.
    private func trimBottomSlackAfterUserScroll(in scrollView: NSScrollView) {
        guard stickyBottom.mode == .userScrolledUp else { return }
        trimUnreachedBottomSlack(in: scrollView)
    }

    /// Remove the part of `bottomSlack` below the viewport, leaving what it shows.
    private func trimUnreachedBottomSlack(in scrollView: NSScrollView) {
        guard bottomSlack > 0 else { return }
        let clipView = scrollView.contentView
        let contentHeight = layoutEngine.totalHeight
        let reachedSlack = max(
            0, clipView.bounds.origin.y + clipView.bounds.height - scrollView.contentInsets.bottom - contentHeight)
        guard reachedSlack < bottomSlack - 0.5 else { return }
        bottomSlack = reachedSlack
        let targetHeight = max(contentHeight + bottomSlack, unobstructedViewportHeight(in: scrollView))
        isApplyingDocumentHeight = true
        frame.size = CGSize(width: frame.width, height: targetHeight)
        lastClipOriginY = clipView.bounds.origin.y
        isApplyingDocumentHeight = false
        positionResultFooter()
    }

    // MARK: - Scroll Notifications (called by PCodeTranscriptScrollView)

    func handleWillStartLiveScroll() {
        // Rows entering at the top must be measured in the overscan band, where the scroll
        // origin can absorb their new height, not across the edge.
        finishWidthSettling()
        cancelResumingDwellTimer()
        resetSmoothGlide()
        newDividerScrollPending = false
        newDividerWantsScroll = false
        stickyBottom.didStartLiveScroll()
        if !followsLiveOutput { completeUnseenReveals() }
        refreshJumpToBottomVisibility()
        lastClipOriginY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
    }

    func handleDidEndLiveScroll() {
        guard let scrollView = enclosingScrollView else { return }
        let dist = distanceFromBottom(in: scrollView)
        stickyBottom.didEndLiveScroll(distanceFromBottom: dist)
        if stickyBottom.mode == .pinnedToBottom {
            setHasUnreadStreamingContent(false)
        } else {
            refreshJumpToBottomVisibility()
        }
    }

    /// Tracks user scroll movement for both live (trackpad) and legacy wheel scrolls.
    /// This is the only place that reads movement: AppKit posts `boundsDidChange` before
    /// `didLiveScroll`, so a separate live-scroll handler would always see a zero delta
    /// and never unpin, letting the next streamed chunk yank the reader back down.
    func handleBoundsDidChange() {
        guard let scrollView = enclosingScrollView else { return }
        let originY = scrollView.contentView.bounds.origin.y
        // Anything that moves the content (scrolling, or streaming while pinned) drops a peek.
        if abs(originY - lastClipOriginY) > 0.5 { rowPeek.cancel() }
        if isApplyingDocumentHeight {
            lastClipOriginY = originY
            return
        }
        let delta = originY - lastClipOriginY
        var shouldFinishWidthSettling = false
        if abs(delta) > 0.5 {
            // The reader moving the view (wheel, page keys, a drag or scroller click) ends the
            // settle window, so rows entering at the top mount in the overscan band where the
            // origin can absorb their new height. Clamping from the resize itself doesn't.
            if let type = NSApp?.currentEvent?.type, Self.settleEndingEventTypes.contains(type) {
                shouldFinishWidthSettling = true
            }
            let dist = distanceFromBottom(in: scrollView)
            // dist + delta is the distance before this move. Moving up from past the bottom
            // (negative distance) is the elastic bounce-back of an overshoot unless the move
            // lands above `unpinThreshold`; moving up from at or above the bottom always is.
            let movedUp = delta < 0 && (dist + delta > -0.5 || dist > stickyBottom.unpinThreshold)
            let wasDwelling = (stickyBottom.mode == .resumingDwell)
            if stickyBottom.isLiveScrolling {
                stickyBottom.didLiveScroll(distanceFromBottom: dist, movedUpward: movedUp)
            } else {
                // Only re-pin an inactive pane for genuine reader scroll wheel input, not AppKit
                // clip clamping when the window grows or a bottom shell closes.
                let canRePin = isPaneActive || NSApp?.currentEvent?.type == .scrollWheel
                stickyBottom.didLegacyWheelScroll(
                    distanceFromBottom: dist,
                    movedUpward: movedUp,
                    isPaneActive: canRePin)
                if !movedUp && smoothGlide.isActive {
                    smoothGlide.clampToRemaining(dist)
                    notifyGlideActiveIfNeeded()
                }
                if stickyBottom.mode == .pinnedToBottom {
                    setHasUnreadStreamingContent(false)
                }
            }
            if wasDwelling && stickyBottom.mode != .resumingDwell {
                cancelResumingDwellTimer()
            }
            if movedUp && stickyBottom.mode == .userScrolledUp {
                resetSmoothGlide()
                if !followsLiveOutput { completeUnseenReveals() }
            }
            // The reader's own move, not AppKit clamping the origin through a resize.
            if stickyBottom.isLiveScrolling
                || NSApp?.currentEvent.map({ Self.settleEndingEventTypes.contains($0.type) }) == true
            {
                releaseAnswerHoldForReader()
            }
            // Only the user's own scrolling: streaming follows the bottom by itself.
            if !movedUp, dist <= stickyBottom.bottomThreshold, NSApp.currentEvent?.type == .scrollWheel {
                onUserScrolledToEnd?()
            }
            lastClipOriginY = originY
            trimBottomSlackAfterUserScroll(in: scrollView)
            // A wheel scroll while pinned moves the viewport edge the phase may be waiting at.
            if turnPhaseView != nil { positionResultFooter() }
            // Ordinary (non-streaming) scrolling also shows/hides the pill by distance.
            refreshJumpToBottomVisibility()
        }
        if shouldFinishWidthSettling {
            finishWidthSettling()
        }
        mountViewsUnlessCovered(in: pcodeClipViewportRect)
        updateVisibleTurnIfNeeded()
        if !revealQueue.isEmpty, window != nil {
            ensureDisplayLinkRunning()
        }
    }

    // MARK: - Mounting & Reuse Pool

    private func unobstructedViewportHeight(in scrollView: NSScrollView?) -> CGFloat {
        guard let scrollView else { return 0 }
        return max(
            0,
            scrollView.contentView.bounds.height
                - scrollView.contentInsets.top
                - scrollView.contentInsets.bottom)
    }

    /// Rows are mounted (and so measured) this far beyond the visible rect on each side.
    /// Every row has a real height already (see `measureOffscreenRows`), so this only buys
    /// ready-built views for fast flings; each extra viewport costs a few MB of layers.
    static func mountingOverscan(forViewportHeight height: CGFloat) -> CGFloat {
        max(600, height * 1.5)
    }

    /// The band rows are kept mounted in: `rect`, the visible rect plus an overscan margin, and
    /// whatever AppKit has already prepared for responsive scrolling.
    ///
    /// Mounting only the visible rect would recycle the prepared band on every scroll tick and
    /// measure each row as it crosses the top edge, where a wrong height estimate can no longer be
    /// compensated by the scroll origin and shoves the visible content down mid-scroll.
    private func mountingRect(including rect: NSRect) -> NSRect {
        let visible = pcodeClipViewportRect
        guard visible.height > 0 else { return rect }
        // Live resize remeasures every mounted row per frame, so keep the band tight then, and
        // while a width change settles (`isWidthSettling`).
        let tight = inLiveResize || isWidthSettling
        let overscan = tight ? 0 : Self.mountingOverscan(forViewportHeight: visible.height)
        var band = visible.insetBy(dx: 0, dy: -overscan)
        if !rect.isEmpty, !isWidthSettling {
            band = band.union(rect)
        }
        // AppKit's prepared rect is only refreshed by `prepareContent` and can be large or stale
        // after programmatic scrolls, so cap how far beyond the viewport it can reach.
        let prepared = preparedContentRect.intersection(
            visible.insetBy(dx: 0, dy: -max(overscan, visible.height)))
        if !tight, !prepared.isEmpty {
            band = band.union(prepared)
        }
        let clamped = band.intersection(bounds)
        return clamped.isNull ? .zero : clamped
    }

    /// Everything a finished `mountViews` depends on besides the rows themselves (which
    /// invalidate it directly: see the `didSet`s on `items`, `layoutEngine`, `mountedViews`
    /// and `appliedStates`).
    private struct MountedState: Equatable {
        let range: Range<Int>
        let viewport: CGRect
        let boundsSize: CGSize
        let appearanceGeneration: UInt64
        let selection: PCodeTranscriptSelection?
        let hoveredItemID: String?
        let bottomSlack: CGFloat
        let stickyMode: PCodeStickyBottomState.Mode
        let inLiveResize: Bool
        let isWidthSettling: Bool

        /// Whether a mount in `self` already did everything a mount in `next` would.
        func covers(_ next: MountedState) -> Bool {
            range.lowerBound <= next.range.lowerBound && next.range.upperBound <= range.upperBound
                && viewport == next.viewport && boundsSize == next.boundsSize
                && appearanceGeneration == next.appearanceGeneration && selection == next.selection
                && hoveredItemID == next.hoveredItemID && bottomSlack == next.bottomSlack
                && stickyMode == next.stickyMode && inLiveResize == next.inLiveResize
                && isWidthSettling == next.isWidthSettling
        }
    }

    /// The state the last top-level `mountViews` left, valid until the run loop turns or a row,
    /// the layout or the mounted set changes. AppKit's responsive scrolling calls both
    /// `prepareContent` and `boundsDidChange` for one scroll tick; the second finds this and
    /// skips walking every mounted row again.
    private var lastMountedState: MountedState?
    private var isMountedStateResetScheduled = false
    /// Top-level mounts `mountViewsUnlessCovered` ran and skipped (for tests).
    private(set) var coveredMountRequestCounts = (mounted: 0, skipped: 0)

    private func mountedState(for requestedRect: NSRect) -> MountedState? {
        // Animating rows change on their own between calls; always walk them.
        guard !items.isEmpty, revealQueue.isEmpty, heldShrinkIDs.isEmpty, !isSettlingBottom,
              !smoothGlide.isActive, !isReloadingHistory
        else { return nil }
        return MountedState(
            range: layoutEngine.visibleRange(in: mountingRect(including: requestedRect)),
            viewport: pcodeClipViewportRect,
            boundsSize: bounds.size,
            appearanceGeneration: appearanceGeneration,
            selection: selection,
            hoveredItemID: hoveredItemID,
            bottomSlack: bottomSlack,
            stickyMode: stickyBottom.mode,
            inLiveResize: inLiveResize,
            isWidthSettling: isWidthSettling)
    }

    /// `mountViews` for scroll notifications, skipped when this run-loop turn already mounted
    /// these rows in this state.
    private func mountViewsUnlessCovered(in requestedRect: NSRect) {
        if let last = lastMountedState, let next = mountedState(for: requestedRect), last.covers(next) {
            coveredMountRequestCounts.skipped += 1
            return
        }
        coveredMountRequestCounts.mounted += 1
        mountViews(in: requestedRect)
    }

    private func recordMountedState(for requestedRect: NSRect) {
        lastMountedState = mountedState(for: requestedRect)
        guard lastMountedState != nil, !isMountedStateResetScheduled else { return }
        isMountedStateResetScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isMountedStateResetScheduled = false
            self?.lastMountedState = nil
        }
    }

    private func mountViews(in requestedRect: NSRect, pass: Int = 0) {
        // `reloadHistory` rebuilds the display from `rawItems` once, when it finishes.
        guard !isReloadingHistory, !defersMounts else { return }
        // Parked off screen with its rows let go: they come back when it joins a window again.
        guard !(isParkedUnmounted && window == nil) else { return }
        // Recorded last, after every nested pass and deferred fix-up below.
        defer { if pass == 0 { recordMountedState(for: requestedRect) } }
        // Rows may have moved or been re-configured: a peek must not outlive its row's look.
        defer { if pass == 0 { validateRowPeek() } }
        let rect = mountingRect(including: requestedRect)
        // Rows above the divider change height as they mount and stream.
        defer { if pass == 0 { positionNewDivider() } }
        // Rows moved or changed depth: redraw the guides beside the nested ones.
        defer { if pass == 0 { updateNestingGuides() } }
        guard !items.isEmpty else {
            let unobstructedH = unobstructedViewportHeight(in: enclosingScrollView)
            let targetHeight = max(layoutEngine.totalHeight, unobstructedH)
            if abs(bounds.height - targetHeight) > 0.5 {
                applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: false, allowSmoothGlide: false)
            }
            return
        }
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        guard availableWidth > Self.horizontalPadding * 2 + 1 else { return }
        let column = columnMetrics(forAvailableWidth: availableWidth)
        let range = layoutEngine.visibleRange(in: rect)
        lastMountedRange = range

        var visibleIDs = Set<String>()
        visibleIDs.reserveCapacity(range.count)
        for idx in range {
            visibleIDs.insert(items[idx].id)
        }

        // Recycle views that scrolled out of `rect`.
        for (id, view) in mountedViews where !visibleIDs.contains(id) {
            recycle(view)
            mountedViews.removeValue(forKey: id)
            appliedStates.removeValue(forKey: id)
        }

        let viewportTop = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let viewportHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        releaseShrinkHolds(viewportTop: viewportTop, viewportHeight: viewportHeight)
        var accumulatedScrollDelta: CGFloat = 0
        // While pinned, how far rows wholly above the viewport moved what is on screen
        // (estimates corrected as rows scroll into the overscan band, mostly).
        var pinnedShiftAbove: CGFloat = 0

        for idx in range {
            let item = items[idx]
            let rowView: any PCodeTranscriptRowHosting
            var isFreshMount = false

            if let existing = mountedViews[item.id], existing.itemKind == item.kind {
                rowView = existing
            } else {
                if let existing = mountedViews.removeValue(forKey: item.id) {
                    recycle(existing)
                }
                appliedStates.removeValue(forKey: item.id)
                rowView = dequeueRowView(for: item.kind)
                addSubview(rowView)
                mountedViews[item.id] = rowView
                isFreshMount = true
            }

            let isFullBleedBand = isFullBleedBand(item)
            let span = rowHorizontalSpan(for: item, column: column, availableWidth: availableWidth)
            let effectiveWidth = span.width
            let targetState = AppliedRowState(
                itemID: item.id,
                revision: item.revision,
                width: effectiveWidth,
                appearanceGeneration: appearanceGeneration)

            // A watched job can remount the viewport between thinking deltas.
            // Keep the revision dirty until the next paint, but honor geometry changes.
            let applied = appliedStates[item.id]
            let defersRevision = deferredThinkingID == item.id
                && applied?.width == effectiveWidth && applied?.appearanceGeneration == appearanceGeneration
                && item.isStreamingThought
            let needsConfigure = isFreshMount
                || !layoutEngine.entries[idx].isMeasured
                || (applied != targetState && !defersRevision)

            if needsConfigure {
                let measured = applyRowView(
                    rowView,
                    item: item,
                    index: idx,
                    width: effectiveWidth,
                    bandColumn: isFullBleedBand ? (column.originX, column.proseWidth) : nil)
                appliedStates[item.id] = targetState

                let pinned = stickyBottom.shouldProgrammaticallyPin || (isSettlingBottom && heldAnswerID == nil)
                let before = layoutEngine.entries[idx]
                let holdsShrink = shouldHoldShrink(
                    of: item, at: idx, measured: measured,
                    viewportTop: viewportTop + accumulatedScrollDelta, viewportHeight: viewportHeight)
                userResizedIDs.remove(item.id)
                if holdsShrink {
                    heldShrinkIDs.insert(item.id)
                } else {
                    heldShrinkIDs.remove(item.id)
                }
                let delta = layoutEngine.updateHeight(
                    at: idx,
                    measuredHeight: holdsShrink ? before.height : measured,
                    viewportTop: viewportTop + accumulatedScrollDelta,
                    isPinnedToBottom: pinned)
                accumulatedScrollDelta += delta.scrollOriginDelta
                if pinned, before.yOffset + before.height <= viewportTop + pinnedShiftAbove + 0.5 {
                    pinnedShiftAbove += delta.newTotalHeight - delta.oldTotalHeight
                }

                // Update reveal queue's exact measured extent (horizontal line span for ink-sweep,
                // or pixel-rounded height for curtain).
                if let revealState = revealQueue.state(for: item.id) {
                    switch revealState.style {
                    case .inkSweep:
                        let span = rowView.primaryTextView?.totalInkSweepLength ?? max(120, measured * 4)
                        revealQueue.updateExtent(for: item.id, targetExtent: span)
                    case .curtain:
                        revealQueue.updateExtent(for: item.id, targetExtent: measured)
                    }
                }
            } else {
                let len = rowView.selectableTextLength
                rowView.setSelectedRange(selection?.localRange(forItem: idx, utf16Length: len))
            }

            rowView.setHovered(hoveredItemID == item.id)

            // Position `rowView.frame` BEFORE applying curtain masks so `bounds` is final.
            let entry = layoutEngine.entries[idx]
            let targetFrame = CGRect(
                x: span.x,
                y: entry.yOffset,
                width: effectiveWidth,
                height: entry.height)
            if rowView.frame != targetFrame {
                rowView.frame = targetFrame
            }
            if let codeView = rowView as? PCodeCodeBlockView {
                updateQuoteBars(codeView, at: idx, frame: targetFrame, column: column)
            }

            // Apply active reveal state (or clear if fully revealed).
            if let revealState = revealQueue.state(for: item.id) {
                switch revealState.style {
                case .inkSweep:
                    applyRevealEffect(to: rowView.primaryTextView)
                    rowView.primaryTextView?.inkSweepFrontier = revealState.frontier
                    rowView.setCurtainRevealProgress(nil)
                case .curtain:
                    rowView.primaryTextView?.inkSweepFrontier = nil
                    rowView.setCurtainRevealProgress(
                        revealState.curtainProgress, effect: curtainRevealEffect, params: revealEffectParams)
                }
            } else {
                rowView.primaryTextView?.inkSweepFrontier = nil
                rowView.setCurtainRevealProgress(nil)
            }
        }

        let unobstructedH = unobstructedViewportHeight(in: enclosingScrollView)
        let targetHeight = max(layoutEngine.totalHeight + bottomSlack, unobstructedH)
        let slackNeedsConsume = bottomSlack > 0
            && (stickyBottom.mode == .pausedAway || stickyBottom.mode == .resumingDwell)
            && layoutEngine.totalHeight > lastAppliedContentHeight + 0.5
        // A settle that stopped at the answer's top stays there: measuring the rows below
        // it must not carry the view on to the bottom.
        let settlingPin = isSettlingBottom && heldAnswerID == nil
        let needsSettlingPin = settlingPin
            && (smoothGlide.isActive || (enclosingScrollView.map { abs(distanceFromBottom(in: $0)) > 0.5 } ?? false))
        if abs(bounds.height - targetHeight) > 0.5 || abs(accumulatedScrollDelta) > 0.5 || slackNeedsConsume || needsSettlingPin {
            let pinOnApply = stickyBottom.shouldProgrammaticallyPin || settlingPin
            applyDocumentHeight(
                layoutEngine.totalHeight,
                scrollOriginDelta: accumulatedScrollDelta,
                pinIfNeeded: pinOnApply,
                allowSmoothGlide: !isSettlingBottom,
                pinnedShiftAbove: pinnedShiftAbove)
            if pass < 4, layoutEngine.visibleRange(in: mountingRect(including: requestedRect)) != range {
                mountViews(in: requestedRect, pass: pass + 1)
            }
        }
        // Evaluate against the post-applyDocumentHeight clip viewport so a queued reveal that
        // entered view via resize, inset change, or height shrink wakes a paused display link.
        wakeRevealIfVisible()
        if pass == 0 {
            scheduleOffscreenMeasuring()
            scheduleSectionFoldCheck()
        }
    }

    // MARK: - Background Measuring

    /// One unmounted row view per kind, used only to lay out rows nobody can see yet.
    private var measuringViews: [PCodeTranscriptItem.Kind: any PCodeTranscriptRowHosting] = [:]
    private var isOffscreenMeasuringScheduled = false
    /// Set while `measureOffscreenRows` configures rows, so it doesn't churn the attributed cache.
    private var isMeasuringOffscreen = false
    /// Main-thread time one idle slice may spend measuring.
    static let offscreenMeasureBudget: TimeInterval = 0.004
    /// Default row radius above and below the viewport that background idle slices pre-measure.
    /// Keeps scrolling smooth around the reader (and re-arms automatically on scroll) without
    /// walking an entire multi-thousand-row history after every panel resize.
    static let defaultOffscreenMeasureRadius = 80
    /// Row radius for background idle slices; `0` disables background offscreen measuring (e.g. Peek).
    var offscreenMeasureRadius: Int = defaultOffscreenMeasureRadius

    /// Queue an idle slice that replaces estimated heights with measured ones in a bounded
    /// window around the viewport, so scrolling near the reader never lands on a row whose
    /// height is still a guess. Re-arms from `mountViews` whenever the viewport moves.
    private func scheduleOffscreenMeasuring(after delay: TimeInterval = 0.03) {
        guard isPaneOnScreen, offscreenMeasureRadius > 0,
              window != nil, layoutEngine.mayHaveUnmeasured, !isOffscreenMeasuringScheduled
        else { return }
        isOffscreenMeasuringScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.isOffscreenMeasuringScheduled = false
            // Hidden panes measure once shown (mounting schedules again).
            guard self.isPaneOnScreen, self.offscreenMeasureRadius > 0,
                  self.window != nil, !self.isHiddenOrHasHiddenAncestor
            else { return }
            // Stay out of the way of frames that are animating; rows near the viewport are
            // measured by mounting anyway.
            if self.stickyBottom.isLiveScrolling || self.inLiveResize || self.isWidthSettling || self.isReloadingHistory
                || self.isSettlingBottom || self.smoothGlide.isActive || self.displayLink != nil
                || self.enclosingScrollView?.needsLayout == true
                || self.enclosingScrollView?.contentView.needsLayout == true
            {
                self.scheduleOffscreenMeasuring(after: 0.15)
                return
            }
            let result = self.measureOffscreenRowsInternal(
                budget: Self.offscreenMeasureBudget,
                maxDistance: self.offscreenMeasureRadius)
            // Stop scheduling once every row in the viewport neighborhood is measured; scrolling
            // schedules again via `mountViews` if unmeasured rows remain farther away.
            guard !result.windowExhausted else { return }
            // Leave the run loop room between slices; back off when nothing could be measured
            // (e.g. a pane too narrow to lay out), or this would spin the main thread.
            self.scheduleOffscreenMeasuring(after: result.measured > 0 ? 0.012 : 0.5)
        }
    }

    /// Measure unmounted, unmeasured rows nearest the viewport first (above before below, since
    /// that is where scrolling heads), for up to `budget` seconds. When `maxDistance` is set,
    /// only rows within `maxDistance` of the visible range are considered; `nil` walks the whole
    /// document. Rows wholly above the viewport move the scroll origin with them, so nothing on
    /// screen shifts. Returns how many were measured.
    @discardableResult
    func measureOffscreenRows(budget: TimeInterval, maxDistance: Int? = nil) -> Int {
        measureOffscreenRowsInternal(budget: budget, maxDistance: maxDistance).measured
    }

    /// Test hook: offset measured heights for `indices` by `delta` (rounding at `backingScale`),
    /// resync mounted views to that baseline, and mark `indices` unmeasured so a subsequent
    /// `measureOffscreenRows` observes exact sub-point deltas.
    func perturbEstimatedHeightsForTesting(indices: Range<Int>, delta: CGFloat, backingScale: CGFloat = 2) {
        layoutEngine.backingScale = max(backingScale, 1)
        let viewportTop = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        for i in indices where layoutEngine.entries.indices.contains(i) {
            let h = layoutEngine.entries[i].height
            _ = layoutEngine.updateHeight(
                at: i,
                measuredHeight: max(1, h + delta),
                viewportTop: viewportTop,
                isPinnedToBottom: false)
        }
        remountVisibleViews()
        for i in indices where layoutEngine.entries.indices.contains(i) {
            layoutEngine.markUnmeasured(at: i)
        }
    }

    private func hasUnreconciledClipHeight(in scrollView: NSScrollView) -> Bool {
        let clipHeight = scrollView.contentView.bounds.height
        return clipHeight > 0 && lastReconciledClipHeight > 0 && abs(clipHeight - lastReconciledClipHeight) > 0.5
    }

    private func measureOffscreenRowsInternal(
        budget: TimeInterval,
        maxDistance: Int?
    ) -> (measured: Int, windowExhausted: Bool) {
        guard !isReloadingHistory, !items.isEmpty, items.count == layoutEngine.entries.count else {
            return (0, true)
        }
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        guard availableWidth > Self.horizontalPadding * 2 + 1 else { return (0, false) }
        let column = columnMetrics(forAvailableWidth: availableWidth)
        let visible = layoutEngine.visibleRange(in: pcodeClipViewportRect)
        let deadline = Date().addingTimeInterval(budget)
        let viewportTop = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        if stickyBottom.shouldProgrammaticallyPin,
           !smoothGlide.isActive,
           !isSettlingBottom,
           !inLiveResize,
           !isWidthSettling,
           let scrollView = enclosingScrollView,
           !scrollView.needsLayout,
           !scrollView.contentView.needsLayout,
           !hasUnreconciledClipHeight(in: scrollView),
           distanceFromBottom(in: scrollView) > stickyBottom.bottomThreshold
        {
            stickyBottom.unpinForUserAction()
            refreshJumpToBottomVisibility()
        }
        let pinned = stickyBottom.shouldProgrammaticallyPin

        let lowerLimit = maxDistance.map { max(0, visible.lowerBound - max(0, $0)) } ?? 0
        let upperLimit = maxDistance.map { min(items.count, visible.upperBound + max(0, $0)) } ?? items.count

        var above = min(visible.lowerBound, items.count) - 1
        var below = max(visible.upperBound, 0)
        var accumulatedScrollDelta: CGFloat = 0
        var pinnedShiftAbove: CGFloat = 0
        var totalHeightDelta: CGFloat = 0
        var earliestChangedIndex: Int?
        var measuredCount = 0
        var windowExhausted = true
        // Paused-away slack is consumed by any growth, so growth above the viewport would
        // pull the clip back and move the rows on screen. Leave those rows to mounting then.
        let skipAbove = bottomSlack > 0
            && (stickyBottom.mode == .pausedAway || stickyBottom.mode == .resumingDwell)
        isMeasuringOffscreen = true
        while above >= lowerLimit || below < upperLimit {
            if measuredCount > 0 && Date() >= deadline {
                windowExhausted = false
                break
            }
            let idx: Int
            if above >= lowerLimit
                && (below >= upperLimit || (visible.lowerBound - above) <= 2 * (below - visible.upperBound + 1))
            {
                idx = above
                above -= 1
            } else {
                idx = below
                below += 1
            }
            let item = items[idx]
            guard !layoutEngine.entries[idx].isMeasured else { continue }
            // Mounted and revealing rows are measured by mounting; they still count as pending.
            if mountedViews[item.id] != nil || revealQueue.state(for: item.id) != nil
                || (skipAbove && idx < visible.lowerBound)
            {
                windowExhausted = false
                continue
            }

            let view = measuringView(for: item.kind)
            let span = rowHorizontalSpan(for: item, column: column, availableWidth: availableWidth)
            let measured = applyRowView(
                view,
                item: item,
                index: idx,
                width: span.width,
                bandColumn: isFullBleedBand(item) ? (column.originX, column.proseWidth) : nil)
            view.resetForTranscriptReuse()

            let before = layoutEngine.entries[idx]
            let delta = layoutEngine.updateHeight(
                at: idx,
                measuredHeight: measured,
                viewportTop: viewportTop + accumulatedScrollDelta,
                isPinnedToBottom: pinned)
            let rowHeightDelta = delta.newTotalHeight - delta.oldTotalHeight
            if abs(rowHeightDelta) > 0.0001 {
                totalHeightDelta += rowHeightDelta
                earliestChangedIndex = earliestChangedIndex.map { min($0, idx) } ?? idx
            }
            accumulatedScrollDelta += delta.scrollOriginDelta
            if pinned, before.yOffset + before.height <= viewportTop + pinnedShiftAbove + 0.5 {
                pinnedShiftAbove += rowHeightDelta
            }
            measuredCount += 1
        }
        isMeasuringOffscreen = false
        if windowExhausted && lowerLimit == 0 && upperLimit == items.count {
            layoutEngine.mayHaveUnmeasured = false
        }
        guard measuredCount > 0 else { return (0, windowExhausted) }

        // If every measured row matched its estimate, no frames or document height moved.
        guard abs(totalHeightDelta) > 0.0001 || abs(accumulatedScrollDelta) > 0.0001 || abs(pinnedShiftAbove) > 0.0001 else {
            return (measuredCount, windowExhausted)
        }

        applyDocumentHeight(
            layoutEngine.totalHeight,
            scrollOriginDelta: accumulatedScrollDelta,
            pinIfNeeded: pinned,
            allowSmoothGlide: false,
            pinnedShiftAbove: pinnedShiftAbove)
        // Mounted rows move only when a row at or above the mounted range changed height,
        // or when the visible range moved outside what is already mounted.
        let postVisible = layoutEngine.visibleRange(in: pcodeClipViewportRect)
        let mountedMoved = (earliestChangedIndex.map { $0 < lastMountedRange.upperBound } ?? false)
            || postVisible.lowerBound < lastMountedRange.lowerBound
            || postVisible.upperBound > lastMountedRange.upperBound
        if mountedMoved {
            mountViews(in: pcodeClipViewportRect, pass: 1)
        }
        positionNewDivider()
        updateVisibleTurnIfNeeded()
        return (measuredCount, windowExhausted)
    }

    // MARK: Answers never jump upward
    //
    // Hard rule: answer text on screen never moves up because a row above it got shorter
    // on its own (a tool settling, a live output line going away, thinking folding). Pinned
    // to the bottom the view holds its origin on a shrink (it never scrolls backward), so a
    // visible row shrinking would pull everything below it up. Instead the row keeps its
    // height, with the difference as space below its content, until it is off screen or no
    // answer text below it is in view; then it shrinks where nobody sees it, under the usual
    // scroll compensation. The reader expanding or collapsing a row is exempt.

    /// Row kinds whose height changes on their own (state, not reading) and may be held.
    private static func mayHoldShrink(_ kind: PCodeTranscriptItem.Kind) -> Bool {
        switch kind {
        case .tool, .toolGroup, .diff, .thinking, .status, .note: return true
        default: return false
        }
    }

    /// Row kinds that make up an answer the reader may be reading.
    private static func isAnswerText(_ kind: PCodeTranscriptItem.Kind) -> Bool {
        switch kind {
        case .prose, .codeBlock, .table, .narration: return true
        default: return false
        }
    }

    /// Whether answer text below row `index` is in the viewport.
    private func answerTextVisible(below index: Int, viewportTop: CGFloat, viewportHeight: CGFloat) -> Bool {
        let viewportBottom = viewportTop + viewportHeight
        var j = index + 1
        while j < items.count, j < layoutEngine.entries.count {
            let entry = layoutEngine.entries[j]
            if entry.yOffset >= viewportBottom { return false }
            if entry.yOffset + entry.height > viewportTop, Self.isAnswerText(items[j].kind) { return true }
            j += 1
        }
        return false
    }

    /// Whether row `index` stays at its height rather than shrinking to `measured` now.
    private func shouldHoldShrink(
        of item: PCodeTranscriptItem, at index: Int, measured: CGFloat,
        viewportTop: CGFloat, viewportHeight: CGFloat
    ) -> Bool {
        guard viewportHeight > 0, layoutEngine.entries.indices.contains(index) else { return false }
        let before = layoutEngine.entries[index]
        // A first measurement only corrects an estimate; it was never shown at that height.
        guard before.isMeasured, measured < before.height - 0.5,
              (heldShrinkIDs.contains(item.id) || Self.mayHoldShrink(item.kind)), !userResizedIDs.contains(item.id),
              before.yOffset + before.height > viewportTop + 0.5
        else { return false }
        return answerTextVisible(below: index, viewportTop: viewportTop, viewportHeight: viewportHeight)
    }

    /// Let held rows shrink once that can no longer move answer text on screen.
    private func releaseShrinkHolds(viewportTop: CGFloat, viewportHeight: CGFloat) {
        guard !heldShrinkIDs.isEmpty else { return }
        for id in heldShrinkIDs {
            guard let idx = itemIndexByID[id], layoutEngine.entries.indices.contains(idx) else {
                heldShrinkIDs.remove(id)
                continue
            }
            let entry = layoutEngine.entries[idx]
            if entry.yOffset + entry.height > viewportTop + 0.5,
               answerTextVisible(below: idx, viewportTop: viewportTop, viewportHeight: viewportHeight)
            {
                continue
            }
            heldShrinkIDs.remove(id)
            appliedStates.removeValue(forKey: id)
            layoutEngine.markUnmeasured(at: idx)
        }
    }

    /// True while a row is kept taller than its content by the rule above (for tests).
    func isHoldingShrink(id: String) -> Bool { heldShrinkIDs.contains(id) }

    private func measuringView(for kind: PCodeTranscriptItem.Kind) -> any PCodeTranscriptRowHosting {
        if let view = measuringViews[kind] { return view }
        let view = dequeueRowView(for: kind)
        measuringViews[kind] = view
        return view
    }

    /// Every collapsed tool, edit and group row (running or settled, sub-agent or job) is
    /// one quiet line, so a run of them stacks flush into an even list. Being stackable
    /// never depends on running state, so a call settling in place never shifts spacing.
    nonisolated private static func isStackableTool(_ item: PCodeTranscriptItem) -> Bool {
        switch item.payload {
        case .tool(_, let isExpanded), .diff(_, let isExpanded):
            return !isExpanded
        case .toolGroup(let payload):
            return !payload.isExpanded
        default:
            return false
        }
    }

    /// Collapse vertical gaps between consecutive collapsed tool/group rows at the same
    /// depth so a run of one-line rows reads as one even list.
    nonisolated static func normalizeStackedToolSpacings(_ list: inout [PCodeTranscriptItem]) {
        guard list.count > 1 else { return }
        for i in 0..<(list.count - 1) where stacksFlush(list[i], onto: list[i + 1]) {
            list[i] = list[i].withSpacingAfter(0)
        }
    }

    /// Whether `item` and the row after it stack with no gap. A sectioned stretch's rollup
    /// keeps the gap above it, so it reads apart from the sections rather than as their
    /// last row. Running rows still stack flush under it: a row leaving that tail for its
    /// section then leaves the stretch exactly as tall as it was.
    nonisolated private static func stacksFlush(_ item: PCodeTranscriptItem, onto next: PCodeTranscriptItem) -> Bool {
        guard isStackableTool(item), isStackableTool(next), item.depth == next.depth else { return false }
        if case .toolGroup(let payload) = next.payload, payload.isDigest { return false }
        return true
    }

    /// Whether `index` is a top-level command or sub-agent listed under a sectioned stretch's
    /// `Commands` or `Sub-agents` heading (`sectionStretches` spaces those rows at 5pt).
    private func isListedInSection(at index: Int) -> Bool {
        guard groupTools, items.indices.contains(index), items[index].depth == 0 else { return false }
        var scan = index - 1
        while scan >= 0 {
            let candidate = items[scan]
            if candidate.depth > 0 {
                scan -= 1
                continue
            }
            switch candidate.payload {
            case .note(_, .commandHeading), .note(_, .agentHeading):
                return true
            case .tool:
                scan -= 1
            default:
                return false
            }
        }
        return false
    }

    private func baseSpacingAfter(for item: PCodeTranscriptItem, at index: Int) -> CGFloat {
        if groupTools, (index + 1) < items.count, items[index + 1].depth > item.depth {
            switch item.payload {
            case .tool(_, let isExpanded):
                return PCodeToolGrouper.parentSpacingAfter(isExpanded: isExpanded)
            case .toolGroup(let payload) where payload.isExpanded:
                return 4
            default:
                break
            }
        }
        if isListedInSection(at: index) {
            // The last row of one section, ahead of the next one's heading.
            if (index + 1) < items.count, case .note(_, let tone) = items[index + 1].payload, tone.isHeading {
                return PCodeToolGrouper.sectionGap
            }
            return 5
        }
        if let rawIdx = rawItemIndexByID[item.id], rawItems.indices.contains(rawIdx) {
            let rawSpacing = rawItems[rawIdx].spacingAfter
            if groupTools,
               item.depth == 0,
               (index + 1) < items.count,
               items[index + 1].depth == 0,
               items[index + 1].kind == .tool || items[index + 1].kind == .diff
            {
                return min(rawSpacing, 5)
            }
            return rawSpacing
        }
        switch item.payload {
        case .tool: return 4
        case .toolGroup(let payload): return payload.isExpanded ? 4 : (payload.isDigest ? 5 : 6)
        default: return item.spacingAfter
        }
    }

    /// Re-sync `spacingAfter` (and `layoutEngine`) for `index - 1` and `index` after an
    /// in-place mutation (`toggleToolExpansion`, ungrouped upsert, or item removal).
    private func syncStackedToolSpacing(around index: Int) {
        let lo = max(0, index - 1)
        let hi = min(items.count - 1, index)
        guard lo <= hi else { return }
        for i in lo...hi {
            let item = items[i]
            let joinsNext = (i + 1) < items.count && Self.stacksFlush(item, onto: items[i + 1])
            let desired: CGFloat
            if joinsNext {
                desired = 0
            } else if groupTools && item.spacingAfter > 0.001 {
                // Keep non-zero spacing chosen by projection (a stretch's trailing spacing or
                // a section list's 5pt gap) rather than overwriting it from `rawItems`.
                continue
            } else {
                desired = baseSpacingAfter(for: item, at: i)
            }
            if abs(item.spacingAfter - desired) > 0.001 {
                items[i] = item.withSpacingAfter(desired)
                layoutEngine.updateSpacingAfter(at: i, spacingAfter: desired)
            }
        }
    }

    private func applyRowView(
        _ rowView: any PCodeTranscriptRowHosting,
        item: PCodeTranscriptItem,
        index: Int,
        width: CGFloat,
        bandColumn: (originX: CGFloat, width: CGFloat)? = nil
    ) -> CGFloat {
        switch (rowView, item.payload) {
        case (let view as PCodePromptRowView, .prompt(let label, let text, let isSide)):
            view.pasteboard = pasteboard
            var event = item.eventCard
            if toggledEventIDs.contains(item.id) { event?.expanded.toggle() }
            let sideTint = isSide || item.fromSide
            let attr = cachedPromptAttributedString(
                for: item.id,
                label: label,
                text: text,
                isSide: sideTint,
                promptSource: item.promptSource)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let actions = isSide ? nil : buildTurnRowActions(forItemAt: index)
            let siblings = isSide ? nil : buildPromptSiblingActions(for: item.turnID)
            return view.configure(
                attributedText: attr,
                isSidePrompt: sideTint,
                style: promptStyle,
                width: width,
                theme: theme,
                selectedRange: localSel,
                bandColumn: bandColumn,
                promptText: item.promptSource == "event_group" ? "" : text,
                turnActions: actions,
                siblingActions: siblings,
                event: event,
                onToggleEvent: { [weak self] in self?.toggleEvent(id: item.id) },
                onOpenEvent: onOpenEvent.map { open in
                    { open(item.promptSource, item.promptSource == "schedule" ? text : event?.target ?? "") }
                })

        case (let view as PCodeProseRowView, .prose(let markdown, let refDefs, let copyMarkdown, let showCopyButton, let indent, let quoteCopyText)):
            view.pasteboard = pasteboard
            let attr = cachedProseAttributedString(
                for: item.id,
                markdown: markdown,
                referenceDefinitions: refDefs,
                indent: indent)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let actions = showCopyButton
                ? buildTurnRowActions(forItemAt: index, copyMarkdown: copyMarkdown)
                : nil
            return view.configure(
                attributedText: attr,
                copyMarkdown: copyMarkdown,
                showCopyButton: showCopyButton,
                quoteCopyText: quoteCopyText,
                width: width,
                theme: theme,
                selectedRange: localSel,
                turnActions: actions)

        case (let view as PCodeAnswerActionsRowView, .answerActions(let copyMarkdown)):
            view.pasteboard = pasteboard
            let actions = buildTurnRowActions(forItemAt: index, copyMarkdown: copyMarkdown)
            return view.configure(
                copyMarkdown: copyMarkdown,
                width: width,
                theme: theme,
                turnActions: actions)

        case (let view as PCodeCodeBlockView, .codeBlock(let lang, let code, let fullCopy, let showHeader, _, _)):
            let localSel = selection?.localRange(forItem: index, utf16Length: (code as NSString).length)
            return view.configure(
                code: code,
                fullCopyCode: fullCopy,
                language: lang,
                showHeader: showHeader,
                width: width,
                naturalWidth: ownNaturalWidth(for: item),
                typography: typography,
                theme: theme,
                highlighter: highlighter,
                documentView: self,
                selectedRange: localSel)

        case (let view as PCodeTableBlockView, .table(let table)):
            let localSel = selection?.localRange(forItem: index, utf16Length: (table.plainText as NSString).length)
            return view.configure(
                table: table,
                width: width,
                metrics: naturalMeasure(for: item).tableMetrics,
                typography: typography,
                theme: theme,
                documentView: self,
                selectedRange: localSel)

        case (let view as PCodeToolCardView, .tool(let call, let isExpanded)):
            let attr = cachedToolAttributedString(for: item.id, call: call, isExpanded: isExpanded)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let inspectAction = toolInspectAction(itemID: item.id, call: call)
            return view.configure(
                call: call,
                isExpanded: isExpanded,
                attributedText: attr,
                width: width,
                theme: theme,
                selectedRange: localSel,
                trailingMeta: .some(cachedToolTrailingMeta(for: item, call: call, isExpanded: isExpanded)),
                typography: typography,
                onToggle: { [weak self] in
                    self?.toggleToolExpansion(id: item.id)
                },
                onInspect: inspectAction)

        case (let view as PCodeToolGroupCardView, .toolGroup(let payload)):
            let attr = cachedToolGroupAttributedString(for: item.id, payload: payload)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let groupInspect = groupInspectAction(at: index, item: item, payload: payload)
            return view.configure(
                payload: payload,
                groupID: item.id,
                attributedText: attr,
                width: width,
                lineHeight: PCodeToolGroupCardView.lineHeight(typography),
                theme: theme,
                selectedRange: localSel,
                typography: typography,
                onToggle: { [weak self] in
                    self?.toggleToolGroupExpansion(id: item.id)
                },
                onInspect: groupInspect?.action,
                inspectTooltip: groupInspect?.tooltip,
                fadeSummaryOnAbsorb: PCodeTranscriptPreferences.shared.foldSummaryFade)

        case (let view as PCodeDiffCardView, .diff(let payload, let isExpanded)):
            let attr = isExpanded
                ? cachedDiffAttributedString(for: item.id, payload: payload)
                : NSAttributedString()
            let localSel = isExpanded ? selection?.localRange(forItem: index, utf16Length: attr.length) : nil
            let inspectAction = diffInspectAction(payload: payload)
            let inspectFileAction = diffOpenFileAction(payload: payload)
            return view.configure(
                payload: payload,
                isExpanded: isExpanded,
                attributedPatch: attr,
                width: width,
                naturalWidth: isExpanded ? ownNaturalWidth(for: item) : 0,
                typography: typography,
                theme: theme,
                documentView: self,
                selectedRange: localSel,
                onToggle: { [weak self] in
                    self?.toggleDiffExpansion(id: item.id)
                },
                onInspect: inspectAction,
                onInspectFile: inspectFileAction)

        case (let view as PCodeThinkingCardView, .thinking(let thinking)):
            view.setEnvironmentVisible(isPaneOnScreen)
            let attr = cachedThinkingAttributedString(for: item.id, thinking: thinking)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                thinking: thinking,
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel)

        case (let view as PCodeNoteRowView, .note(let text, let tone)):
            let attr = cachedNoteAttributedString(for: item.id, text: text, tone: tone)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                selectedRange: localSel,
                tone: tone,
                typography: typography)

        case (let view as PCodeStatusRowView, .status(let status)):
            let attr = cachedStatusAttributedString(for: item.id, status: status)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                selectedRange: localSel)

        case (let view as PCodeContinuationRowView, .continuation(let kind)):
            let attr = cachedContinuationAttributedString(for: item.id, kind: kind)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel)

        case (let view as PCodeNarrationRowView, .narration(let note)):
            let attr = cachedNarrationAttributedString(for: item.id, payload: note)
            let localSel = note.isExpanded ? nil : selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                payload: note,
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel,
                onToggle: { [weak self] in
                    self?.toggleNarrationExpansion(id: item.id)
                })

        default:
            return 0
        }
    }

    func eventIsExpanded(_ item: PCodeTranscriptItem) -> Bool {
        guard let card = item.eventCard else { return false }
        return card.expanded != toggledEventIDs.contains(item.id)
    }

    func toggleEvent(id: String) {
        guard let index = itemIndexByID[id], let card = items[index].eventCard else { return }
        if card.expanded == toggledEventIDs.contains(id) { unpinFromBottom() }
        if !toggledEventIDs.insert(id).inserted { toggledEventIDs.remove(id) }
        userResizedIDs.insert(id)
        appliedStates.removeValue(forKey: id)
        if card.source == "event_group" {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: true, isUserToggle: true)
        } else {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    private func toggleNarrationExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .narration(let note) = items[index].payload
        else { return }
        if !note.isExpanded, let mounted = mountedViews[id] as? PCodeNarrationRowView, !mounted.isExpandable {
            return
        }
        if note.isExpanded {
            expandedNoteIDs.remove(id)
        } else {
            unpinFromBottom()
            expandedNoteIDs.insert(id)
        }
        // The note row keeps its ID across states, so it anchors the viewport while the
        // message's own rows mount or unmount below it.
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: true, isUserToggle: true)
        if let proxy = accessibilityRowProxies[id],
           let updatedIdx = itemIndexByID[id],
           items.indices.contains(updatedIdx)
        {
            let meta = accessibilityMetadata(for: items[updatedIdx])
            proxy.setAccessibilityRole(meta.role)
            proxy.setAccessibilityRoleDescription(meta.roleDescription)
            proxy.setAccessibilityLabel(meta.label)
        }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    private func toggleToolGroupExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .toolGroup(let payload) = items[index].payload
        else { return }
        userResizedIDs.insert(id)
        let willExpand = !payload.isExpanded
        let collapseSnapshot: FoldSnapshot?
        if willExpand {
            collapseSnapshot = nil
            clearActiveFoldGhostLayers()
            unpinFromBottom()
            collapsedGroupIDs.remove(id)
            expandedGroupIDs.insert(id)
            // Any held-open settled rows that will join this expanded group visibly at
            // `depth > 0` no longer wait to fold; items that would vanish into a collapsed
            // inner group (or belong to another group) keep their hold.
            for rawItemID in Array(heldOpenIDs)
                where owningExpandedGroupIDForLiveSettle(rawIndex: rawItemIndexByID[rawItemID]) == id
            {
                removeHeldOpen(rawItemID)
            }
        } else {
            // A freshly settled call can already be visible inside an auto-opened group.
            // Don't eject it back below the group when the reader closes it mid-hold.
            if !heldOpenIDs.isEmpty {
                for entry in payload.entries where heldOpenIDs.contains(entry.id) && !entry.isRunning {
                    removeHeldOpen(entry.id)
                }
            }
            var childIDs: [String] = []
            let parentDepth = items[index].depth
            var scan = index + 1
            while scan < items.count && items[scan].depth > parentDepth {
                let child = items[scan]
                if !PCodeToolGrouper.isActive(child) && !heldOpenIDs.contains(child.id) {
                    childIDs.append(child.id)
                }
                scan += 1
            }
            collapseSnapshot = captureCollapseSnapshot(forGroupID: id, childIDs: childIDs)
            expandedGroupIDs.remove(id)
            collapsedGroupIDs.insert(id)
        }
        syncProjectedItems(
            revealNewIDs: [],
            foldSnapshot: collapseSnapshot,
            animateShift: true,
            animateExpandedGroupID: willExpand ? id : nil,
            isUserToggle: true)
        if let proxy = accessibilityRowProxies[id],
           let updatedIdx = itemIndexByID[id],
           items.indices.contains(updatedIdx),
           case .toolGroup = items[updatedIdx].payload
        {
            proxy.setAccessibilityLabel(accessibilityMetadata(for: items[updatedIdx]).label)
        }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    private func toggleToolExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .tool(let call, let isExpanded) = items[index].payload
        else { return }
        userResizedIDs.insert(id)
        // Keep sticky-bottom pinned when expanding a live running command so streaming
        // output stays in view; unpin for historical settled cards.
        if !isExpanded && !call.isRunning {
            unpinFromBottom()
        }
        notifySearchContentWillChange()
        removeAttributedCache(for: id)
        var rawHasNestedChildren = false
        if let rawIdx = rawItemIndexByID[id], rawItems.indices.contains(rawIdx) {
            let parentDepth = rawItems[rawIdx].depth
            rawHasNestedChildren = (rawIdx + 1) < rawItems.count && rawItems[rawIdx + 1].depth > parentDepth
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = PCodeTranscriptItem(
                id: id,
                payload: .tool(call.withNestedSummary(nil), isExpanded: !isExpanded),
                spacingAfter: rawItems[rawIdx].spacingAfter,
                revision: rawItems[rawIdx].revision &+ 1,
                depth: parentDepth)
        }
        let updatedIndex: Int
        if groupTools && call.isDelegate && rawHasNestedChildren {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: true, isUserToggle: true)
            updatedIndex = itemIndexByID[id] ?? index
            NSAccessibility.post(element: self, notification: .layoutChanged)
        } else {
            items[index] = PCodeTranscriptItem(
                id: id,
                payload: .tool(call, isExpanded: !isExpanded),
                spacingAfter: items[index].spacingAfter,
                revision: items[index].revision &+ 1,
                depth: items[index].depth)
            syncStackedToolSpacing(around: index)
            invalidateSearchIndex()
            mountViews(in: pcodeClipViewportRect)
            updatedIndex = index
        }
        if let proxy = accessibilityRowProxies[id], items.indices.contains(updatedIndex) {
            let meta = accessibilityMetadata(for: items[updatedIndex])
            proxy.setAccessibilityLabel(meta.label)
        }
        // If collapsing a long tool card from its bottom button, unpin and keep its top visible.
        if isExpanded, let scrollView = enclosingScrollView, layoutEngine.entries.indices.contains(updatedIndex) {
            let entry = layoutEngine.entries[updatedIndex]
            let vis = scrollView.documentVisibleRect
            if entry.yOffset < vis.minY {
                finishWidthSettling()
                unpinFromBottom()
                let targetY = max(-scrollView.contentInsets.top, entry.yOffset - 12)
                isApplyingDocumentHeight = true
                scrollView.contentView.scroll(to: CGPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                lastClipOriginY = scrollView.contentView.bounds.origin.y
                isApplyingDocumentHeight = false
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }

    private func toggleDiffExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .diff(let payload, let isExpanded) = items[index].payload
        else { return }
        userResizedIDs.insert(id)
        if !isExpanded {
            unpinFromBottom()
        }
        notifySearchContentWillChange()
        removeAttributedCache(for: id)
        if let rawIdx = rawItemIndexByID[id], rawItems.indices.contains(rawIdx) {
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = PCodeTranscriptItem(
                id: id,
                payload: .diff(payload, isExpanded: !isExpanded),
                spacingAfter: rawItems[rawIdx].spacingAfter,
                revision: rawItems[rawIdx].revision &+ 1,
                depth: rawItems[rawIdx].depth)
        }
        items[index] = PCodeTranscriptItem(
            id: id,
            payload: .diff(payload, isExpanded: !isExpanded),
            spacingAfter: items[index].spacingAfter,
            revision: items[index].revision &+ 1,
            depth: items[index].depth)
        syncStackedToolSpacing(around: index)
        invalidateSearchIndex()
        mountViews(in: pcodeClipViewportRect)
        // If collapsing a long diff card from its bottom button, unpin and keep its top visible.
        if isExpanded, let scrollView = enclosingScrollView, layoutEngine.entries.indices.contains(index) {
            let entry = layoutEngine.entries[index]
            let vis = scrollView.documentVisibleRect
            if entry.yOffset < vis.minY {
                finishWidthSettling()
                unpinFromBottom()
                let targetY = max(-scrollView.contentInsets.top, entry.yOffset - 12)
                isApplyingDocumentHeight = true
                scrollView.contentView.scroll(to: CGPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                lastClipOriginY = scrollView.contentView.bounds.origin.y
                isApplyingDocumentHeight = false
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }

    private func remountVisibleViews() {
        appliedStates.removeAll(keepingCapacity: true)
        for (_, rowView) in mountedViews {
            rowView.primaryTextView?.needsDisplay = true
            rowView.needsDisplay = true
        }
        mountViews(in: pcodeClipViewportRect)
    }

    private func dequeueRowView(for kind: PCodeTranscriptItem.Kind) -> any PCodeTranscriptRowHosting {
        if var pool = reusePools[kind], let recycled = pool.popLast() {
            reusePools[kind] = pool
            Self.removeRevealFlashLayers(from: recycled)
            return recycled
        }
        switch kind {
        case .prompt: return PCodePromptRowView()
        case .prose: return PCodeProseRowView()
        case .codeBlock: return PCodeCodeBlockView()
        case .table: return PCodeTableBlockView()
        case .tool: return PCodeToolCardView()
        case .toolGroup: return PCodeToolGroupCardView()
        case .diff: return PCodeDiffCardView()
        case .thinking: return PCodeThinkingCardView()
        case .note: return PCodeNoteRowView()
        case .status: return PCodeStatusRowView()
        case .continuation: return PCodeContinuationRowView()
        case .answerActions: return PCodeAnswerActionsRowView()
        case .narration: return PCodeNarrationRowView()
        }
    }

    /// Spare row views kept per kind. A scroll pass recycles the rows leaving before it mounts
    /// the ones arriving, and a wholesale replace remounts about a viewport's worth, so a few
    /// dozen covers reuse; past that each spare is just TextKit storage and a layer nobody needs.
    static let reusePoolLimitPerKind = 24

    /// Take `view` off screen and keep it for reuse, unless its kind already has enough spares.
    private func recycle(_ view: any PCodeTranscriptRowHosting) {
        view.resetForTranscriptReuse()
        view.removeFromSuperview()
        guard reusePools[view.itemKind, default: []].count < Self.reusePoolLimitPerKind else { return }
        reusePools[view.itemKind, default: []].append(view)
    }

    private func recycleAllMountedViews() {
        for (_, view) in mountedViews {
            recycle(view)
        }
        mountedViews.removeAll()
        appliedStates.removeAll()
    }

    /// Spare row views held for reuse, all kinds together (for tests).
    var reusePoolCount: Int { reusePools.values.reduce(0) { $0 + $1.count } }
    /// Row views currently mounted (for tests).
    var mountedRowCount: Int { mountedViews.count }

    /// Atomic height + scroll-origin update wrapped in `CATransaction` (actions disabled):
    /// growing updates frame then origin; shrinking updates origin then frame to avoid clip clamping.
    /// When `allowSmoothGlide` is true and pinned to bottom on-screen, absorbs downward growth into
    /// `smoothGlide` so `CADisplayLink` glides `clipView.bounds.origin.y` smoothly at 120Hz.
    /// `pinnedShiftAbove` is how much of the height change came from rows wholly above the
    /// viewport: it moves what is on screen, so the slack follows it instead of absorbing it
    /// (which left a blank gap under the last row, or nudged the rows on screen).
    private func applyDocumentHeight(
        _ newHeight: CGFloat,
        scrollOriginDelta: CGFloat,
        pinIfNeeded: Bool,
        allowSmoothGlide: Bool = true,
        pinnedShiftAbove: CGFloat = 0
    ) {
        if let onContentHeightChange, abs(newHeight - lastReportedContentHeight) > 0.5 {
            lastReportedContentHeight = newHeight
            onContentHeightChange(newHeight)
        }
        guard let scrollView = enclosingScrollView else {
            frame.size.height = newHeight
            return
        }
        let clipView = scrollView.contentView
        let oldHeight = frame.size.height
        let unobstructedH = unobstructedViewportHeight(in: scrollView)
        if pinIfNeeded {
            // Slack that keeps the current origin exactly at the bottom. A shrink resets the
            // slack to that; growth and viewport changes may only lower it, so the gap fills
            // before the view scrolls on, and a taller viewport still reveals scrollback.
            // Settling on a reload's or resize's true bottom keeps no slack from rows measured
            // on the way: they shrink from estimates, not from content going away.
            let heightHoldingOrigin = clipView.bounds.origin.y + pinnedShiftAbove
                + clipView.bounds.height - scrollView.contentInsets.bottom
            let holdingSlack = max(0, heightHoldingOrigin - newHeight)
            bottomSlack = newHeight < lastAppliedContentHeight - 0.5 && !isSettlingBottom
                ? holdingSlack
                : min(bottomSlack, holdingSlack)
        } else if bottomSlack > 0 && (stickyBottom.mode == .pausedAway || stickyBottom.mode == .resumingDwell) {
            let growth = max(0, newHeight - lastAppliedContentHeight)
            bottomSlack = max(0, bottomSlack - growth)
        }
        lastAppliedContentHeight = newHeight
        let targetHeight = max(newHeight + bottomSlack, unobstructedH)
        var rawOriginY: CGFloat
        var heldAnswer: String?
        if pinIfNeeded {
            let targetBottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: targetHeight,
                clipHeight: clipView.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            let prevBottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: oldHeight,
                clipHeight: clipView.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            let deltaBottom = targetBottomY - prevBottomY
            let deltaBelow = deltaBottom - pinnedShiftAbove
            let growthDelta = targetBottomY - (clipView.bounds.origin.y + pinnedShiftAbove)
            // Only a streaming turn starts a glide; one in flight when it ends still lands.
            let glides = smoothGlide.isActive || (followsLiveOutput && growthDelta > 0.5)
            if allowSmoothGlide && window != nil && glides {
                if deltaBelow > 0.5 {
                    smoothGlide.addOffset(deltaBelow)
                    ensureDisplayLinkRunning()
                } else if deltaBelow < -0.5 {
                    smoothGlide.absorbShrink(-deltaBelow)
                }
                notifyGlideActiveIfNeeded()
                let scale = max(window?.backingScaleFactor ?? 2.0, 1.0)
                rawOriginY = round((targetBottomY - smoothGlide.remainingOffset) * scale) / scale
            } else {
                smoothGlide.reset()
                notifyGlideActiveIfNeeded()
                rawOriginY = targetBottomY
            }
            if let limit = answerHoldLimit(in: scrollView, pinnedShiftAbove: pinnedShiftAbove), rawOriginY > limit.originY + 0.5 {
                rawOriginY = limit.originY
                heldAnswer = limit.messageID
            }
        } else {
            rawOriginY = clipView.bounds.origin.y + scrollOriginDelta
        }

        let wasApplyingDocumentHeight = isApplyingDocumentHeight
        isApplyingDocumentHeight = true
        defer {
            isApplyingDocumentHeight = wasApplyingDocumentHeight
            lastClipOriginY = clipView.bounds.origin.y
            // A fold or collapse can bring a scrolled-up reader back near the bottom.
            refreshJumpToBottomVisibility()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if targetHeight >= oldHeight {
            frame.size = CGSize(width: clipView.bounds.width, height: targetHeight)
            let clamped = clipView.constrainBoundsRect(
                CGRect(origin: CGPoint(x: clipView.bounds.origin.x, y: rawOriginY), size: clipView.bounds.size))
            if abs(clamped.origin.y - clipView.bounds.origin.y) > 0.25 {
                clipView.scroll(to: clamped.origin)
                scrollView.reflectScrolledClipView(clipView)
            }
        } else {
            let maxOriginY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: targetHeight,
                clipHeight: clipView.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            let clampedY = min(max(-scrollView.contentInsets.top, rawOriginY), maxOriginY)
            if abs(clampedY - clipView.bounds.origin.y) > 0.25 {
                clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: clampedY))
                scrollView.reflectScrolledClipView(clipView)
            }
            frame.size = CGSize(width: clipView.bounds.width, height: targetHeight)
        }
        CATransaction.commit()
        // Unpin at the answer first, so the phase is placed for the state it ends in.
        if let heldAnswer { holdAtAnswer(heldAnswer) }
        positionResultFooter()
    }

    private func distanceFromBottom(in scrollView: NSScrollView) -> CGFloat {
        PCodeStickyBottomState.distanceFromBottom(
            clipOriginY: scrollView.contentView.bounds.origin.y,
            documentHeight: frame.size.height,
            clipHeight: scrollView.contentView.bounds.height,
            topInset: scrollView.contentInsets.top,
            bottomInset: scrollView.contentInsets.bottom)
    }

    /// Distance from the real content bottom (`layoutEngine.totalHeight`), excluding temporary
    /// `bottomSlack` padding left behind by a post-fold shrink so empty slack never triggers
    /// unread / "Jump to bottom" state.
    func contentDistanceFromBottom(in scrollView: NSScrollView) -> CGFloat {
        let contentHeight = max(layoutEngine.totalHeight, unobstructedViewportHeight(in: scrollView))
        return PCodeStickyBottomState.distanceFromBottom(
            clipOriginY: scrollView.contentView.bounds.origin.y,
            documentHeight: contentHeight,
            clipHeight: scrollView.contentView.bounds.height,
            topInset: scrollView.contentInsets.top,
            bottomInset: scrollView.contentInsets.bottom)
    }

    // MARK: - DisplayLink Coalesced Streaming

    private func ensureDisplayLinkRunning() {
        guard displayLink == nil, window != nil else { return }
        lastDisplayLinkTargetTimestamp = nil
        let proxy = PCodeDisplayLinkProxy(target: self)
        let link = displayLink(target: proxy, selector: #selector(PCodeDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = Self.displayLinkFrameRate(for: windowActivity)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Full ProMotion rate for the window being looked at; a background window still
    /// streams smoothly at 60 Hz, and a hidden one only needs to keep the reveal moving.
    static func displayLinkFrameRate(for state: PCodeWindowActivityState) -> CAFrameRateRange {
        switch state {
        case .active: return CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        case .inactiveVisible: return CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        // Not below 20 Hz: a tick's `dt` is capped at 0.05 s, so slower ticks would
        // slow the reveal down instead of stepping it further.
        case .hidden: return CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTargetTimestamp = nil
    }

    /// Wake a paused display link if any queued reveal has entered the current viewport
    /// (e.g. after an unpinned vertical resize, inset change, or height shrink).
    func wakeRevealIfVisible() {
        guard !revealQueue.isEmpty, displayLink == nil, window != nil, isPaneActive else { return }
        if !followsLiveOutput {
            completeAllReveals()
            return
        }
        let visMaxY = revealVisibleMaxY
        let hasVisible = revealQueue.entries.contains { entry in
            guard let idx = itemIndexByID[entry.itemID],
                  layoutEngine.entries.indices.contains(idx)
            else { return true }
            return layoutEngine.entries[idx].yOffset < visMaxY - 2
        }
        if hasVisible {
            ensureDisplayLinkRunning()
        }
    }

    /// Bottom edge, in document coordinates, of the viewport the reader can actually see:
    /// the clip bottom minus `contentInsets.bottom`, because rows scroll on under the composer
    /// dock (and any steering bubbles). Gating reveals on the raw clip bottom swept new rows
    /// while they sat hidden under the dock, so they then glided up already drawn.
    private var revealVisibleMaxY: CGFloat {
        guard let scrollView = enclosingScrollView else { return pcodeClipViewportRect.maxY }
        let clipView = scrollView.contentView
        return convert(clipView.bounds, from: clipView).maxY - scrollView.contentInsets.bottom
    }

    /// How far `entry` may reveal while part of its row is still below `visibleMaxY`, in the
    /// entry's progress units; `nil` once the whole row is in view (or it isn't mounted).
    /// Runs every frame for the head entry, so it must stay cheap: a coordinate conversion and
    /// a binary search over the text view's cached line tops.
    private func revealProgressCap(for entry: PCodeRevealQueue.Entry, visibleMaxY: CGFloat) -> CGFloat? {
        guard let rowView = mountedViews[entry.itemID] else { return nil }
        switch entry.style {
        case .inkSweep:
            guard let textView = rowView.primaryTextView else { return nil }
            // Half a point of slack so a line resting exactly on the fold still counts as shown.
            let localY = textView.convert(CGPoint(x: 0, y: visibleMaxY + 0.5), from: self).y
            return textView.inkSweepLength(aboveY: localY)
        case .curtain:
            let frame = rowView.frame
            let visible = visibleMaxY - frame.minY
            guard frame.height > 0, visible < frame.height else { return nil }
            // Stop the mask's leading edge at the fold, not its solid edge.
            let feather = PCodeCurtainEdge.featherFraction(rowHeight: frame.height)
            return entry.targetExtent * max(0, visible) / (frame.height * (1 + feather))
        }
    }

    var isDisplayLinkRunningForTesting: Bool { displayLink != nil }

    func revealProgressForTesting(itemID: String) -> CGFloat? {
        revealQueue.entries.first { $0.itemID == itemID }?.progress
    }

    func stepDisplayLinkForTesting(dt: TimeInterval) {
        stepDisplayLink(dt: dt)
    }

    fileprivate func handleDisplayLinkTick(_ sender: CADisplayLink) {
        let targetNow = sender.targetTimestamp
        let dt: TimeInterval
        if let last = lastDisplayLinkTargetTimestamp, targetNow > last {
            dt = min(max(targetNow - last, 1.0 / 240.0), 0.05)
        } else {
            dt = 1.0 / 120.0
        }
        lastDisplayLinkTargetTimestamp = targetNow
        stepDisplayLink(dt: dt)
    }

    private func stepDisplayLink(dt: TimeInterval) {
        // One transaction for the whole tick. On its own, the glide's scroll transaction
        // committed (laying out and drawing the window) mid-tick, and the reveal updates
        // below then dirtied layers again for the run loop's commit: two passes a frame.
        CATransaction.begin()
        defer { CATransaction.commit() }
        // 1. Step the 120Hz backlog-paced conveyor smooth-scroll glide while pinned.
        if smoothGlide.isActive {
            if stickyBottom.shouldProgrammaticallyPin, let scrollView = enclosingScrollView {
                let remaining = smoothGlide.step(dt: dt, speedMultiplier: streamingSpeedMultiplier)
                let clipView = scrollView.contentView
                let targetBottomY = PCodeStickyBottomState.bottomOriginY(
                    documentHeight: frame.size.height,
                    clipHeight: clipView.bounds.height,
                    topInset: scrollView.contentInsets.top,
                    bottomInset: scrollView.contentInsets.bottom)
                let scale = max(window?.backingScaleFactor ?? 2.0, 1.0)
                var desiredY = round((targetBottomY - remaining) * scale) / scale
                var heldAnswer: String?
                if let limit = answerHoldLimit(in: scrollView), desiredY > limit.originY + 0.5 {
                    desiredY = limit.originY
                    heldAnswer = limit.messageID
                }
                defer {
                    if let heldAnswer {
                        holdAtAnswer(heldAnswer)
                        positionResultFooter()
                    }
                }
                let clamped = clipView.constrainBoundsRect(
                    CGRect(origin: CGPoint(x: clipView.bounds.origin.x, y: desiredY), size: clipView.bounds.size))
                if abs(clamped.origin.y - clipView.bounds.origin.y) >= (0.5 / scale) {
                    isApplyingDocumentHeight = true
                    isGlideScrolling = true
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    clipView.scroll(to: clamped.origin)
                    scrollView.reflectScrolledClipView(clipView)
                    CATransaction.commit()
                    lastClipOriginY = clipView.bounds.origin.y
                    isGlideScrolling = false
                    isApplyingDocumentHeight = false
                    // The phase line waits at the viewport's bottom edge while the glide runs.
                    if turnPhaseView != nil { positionResultFooter() }
                    // Only remount when the visible item range actually changed.
                    let newVisible = layoutEngine.visibleRange(in: mountingRect(including: pcodeClipViewportRect))
                    if newVisible != lastMountedRange {
                        mountViews(in: pcodeClipViewportRect)
                    }
                }
            } else {
                smoothGlide.reset()
            }
        }
        notifyGlideActiveIfNeeded()

        // 2. Step the visibility-gated visual reveal queue (ink-sweep / curtain).
        var revealMadeProgress = false
        let viewport = pcodeClipViewportRect
        let visMinY = viewport.minY
        let visMaxY = revealVisibleMaxY
        if !revealQueue.isEmpty {
            // Fast-forward items that are already completely above the viewport (e.g. after Jump to bottom).
            let skippedAbove = revealQueue.completeEntries { [weak self] itemID in
                guard let self,
                      let idx = self.itemIndexByID[itemID],
                      self.layoutEngine.entries.indices.contains(idx)
                else { return true }
                let entry = self.layoutEngine.entries[idx]
                return entry.yOffset + entry.height <= visMinY
            }
            for update in skippedAbove {
                guard let rowView = mountedViews[update.itemID] else { continue }
                rowView.primaryTextView?.inkSweepFrontier = nil
                rowView.setCurtainRevealProgress(nil)
            }

            let updates = revealQueue.step(
                dt: dt,
                speedMultiplier: streamingSpeedMultiplier,
                isVisible: { [weak self] itemID in
                    guard let self,
                          let idx = self.itemIndexByID[itemID],
                          self.layoutEngine.entries.indices.contains(idx)
                    else { return true }
                    return self.layoutEngine.entries[idx].yOffset < visMaxY - 2
                },
                maxProgress: { [weak self] entry in
                    self?.revealProgressCap(for: entry, visibleMaxY: visMaxY)
                })
            revealMadeProgress = !updates.isEmpty
            for update in updates {
                guard let rowView = mountedViews[update.itemID] else { continue }
                switch update.style {
                case .inkSweep:
                    applyRevealEffect(to: rowView.primaryTextView)
                    rowView.primaryTextView?.inkSweepFrontier = update.frontier
                case .curtain:
                    rowView.setCurtainRevealProgress(
                        update.curtainProgress, effect: curtainRevealEffect, params: revealEffectParams)
                }
            }
        }

        // Pause the display link when idle OR when scrolled up with only offscreen reveals queued
        // (avoids spinning at 120Hz while scrolled up; resumes on scroll/Jump to bottom).
        if !smoothGlide.isActive && (revealQueue.isEmpty || !revealMadeProgress) {
            if !revealQueue.isEmpty {
                // Never leave an already-visible or partially-revealed row stranded with a mask
                // when the display link pauses.
                var visibleStallDetails: [String] = []
                let completed = revealQueue.completeEntriesMatching { entry in
                    let isPartial = entry.progress > 0
                    let yOffset: CGFloat?
                    let kindName: String
                    if let idx = self.itemIndexByID[entry.itemID],
                       self.layoutEngine.entries.indices.contains(idx)
                    {
                        yOffset = self.layoutEngine.entries[idx].yOffset
                        kindName = "\(self.items[idx].kind)"
                    } else {
                        yOffset = nil
                        kindName = "missing"
                    }
                    let isVisible = yOffset.map { $0 < visMaxY - 2 } ?? true
                    if isPartial || isVisible {
                        // Held at the fold is not a stall: everything on screen is revealed. With
                        // no glide coming, the rest completes out of sight below the fold.
                        let heldAtFold = self.revealProgressCap(for: entry, visibleMaxY: visMaxY)
                            .map { entry.progress >= $0 - 0.01 } ?? false
                        if isVisible, !heldAtFold {
                            let yDesc = yOffset.map { String(format: "%.1f", $0) } ?? "nil"
                            visibleStallDetails.append(
                                "\(entry.itemID)(\(kindName), \(entry.style), "
                                + "\(String(format: "%.1f/%.1f", entry.progress, entry.targetExtent)), y=\(yDesc))")
                        }
                        return true
                    }
                    return false
                }
                for update in completed {
                    guard let rowView = mountedViews[update.itemID] else { continue }
                    rowView.primaryTextView?.inkSweepFrontier = nil
                    rowView.setCurtainRevealProgress(nil)
                }
                if !visibleStallDetails.isEmpty {
                    NSLog(
                        "PCodeTranscript: reveal stalled on display-link pause "
                        + "(visMaxY=%.1f, sticky=%@, remaining=%ld); force-completed: %@",
                        visMaxY,
                        "\(stickyBottom.mode)",
                        revealQueue.entries.count,
                        visibleStallDetails.joined(separator: ", "))
                }
                // What is left is out of sight. Once the turn is over it must not wait there
                // to sweep in when the reader scrolls to it.
                if !followsLiveOutput { completeAllReveals() }
            }
            stopDisplayLink()
        }
    }

    private func resetSmoothGlide() {
        smoothGlide.reset()
        notifyGlideActiveIfNeeded()
    }

    private func notifyGlideActiveIfNeeded() {
        let active = smoothGlide.isActive && stickyBottom.mode == .pinnedToBottom
        guard active != lastNotifiedGlideActive else { return }
        lastNotifiedGlideActive = active
        onSmoothGlideActiveChanged?(active)
    }

    private func remapSelection(
        from endpoints: (anchorID: String, anchorOffset: Int, focusID: String, focusOffset: Int)?
    ) {
        guard let endpoints else {
            clampSelectionToCurrentItems()
            return
        }
        guard let newAnchorIdx = itemIndexByID[endpoints.anchorID],
              let newFocusIdx = itemIndexByID[endpoints.focusID]
        else {
            selection = nil
            updateMountedSelectionHighlights()
            return
        }
        let anchorMax = (plainTextForCopy(at: newAnchorIdx) as NSString).length
        let focusMax = (plainTextForCopy(at: newFocusIdx) as NSString).length
        let remapped = PCodeTranscriptSelection(
            anchor: .init(itemIndex: newAnchorIdx, utf16Offset: min(max(0, endpoints.anchorOffset), anchorMax)),
            focus: .init(itemIndex: newFocusIdx, utf16Offset: min(max(0, endpoints.focusOffset), focusMax)))
        selection = remapped.isEmpty ? nil : remapped
        updateMountedSelectionHighlights()
    }

    private func clampSelectionToCurrentItems() {
        guard var sel = selection else { return }
        guard !items.isEmpty else {
            selection = nil
            return
        }
        let maxIdx = items.count - 1
        if sel.anchor.itemIndex > maxIdx {
            let maxLen = (plainTextForCopy(at: maxIdx) as NSString).length
            sel.anchor = .init(itemIndex: maxIdx, utf16Offset: maxLen)
        } else {
            let maxLen = (plainTextForCopy(at: sel.anchor.itemIndex) as NSString).length
            sel.anchor = .init(itemIndex: sel.anchor.itemIndex, utf16Offset: min(max(0, sel.anchor.utf16Offset), maxLen))
        }
        if sel.focus.itemIndex > maxIdx {
            let maxLen = (plainTextForCopy(at: maxIdx) as NSString).length
            sel.focus = .init(itemIndex: maxIdx, utf16Offset: maxLen)
        } else {
            let maxLen = (plainTextForCopy(at: sel.focus.itemIndex) as NSString).length
            sel.focus = .init(itemIndex: sel.focus.itemIndex, utf16Offset: min(max(0, sel.focus.utf16Offset), maxLen))
        }
        selection = sel.isEmpty ? nil : sel
    }

    // MARK: - Model-Owned Cross-Item Selection & Copy

    override func pressureChange(with event: NSEvent) {
        if event.stage == 2 && !previewedLink { quickLook(with: event) }
        else { super.pressureChange(with: event) }
    }

    private func previewURL(at point: CGPoint) -> URL? {
        if let link = linkURL(at: point) { return link }
        guard let index = layoutEngine.itemIndex(atY: point.y), items.indices.contains(index),
              case .diff(let diff, _) = items[index].payload,
              let row = mountedViews[items[index].id], row.frame.contains(point),
              point.y - row.frame.minY < PCodeDiffCardView.headerHeight,
              let marker = PCodePathLink.markerURL(forPathText: diff.path) else { return nil }
        return PCodePathLink.resolvedLinkURL(marker, in: self)
    }

    override func quickLook(with event: NSEvent) {
        guard !previewedLink else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let url = previewURL(at: point), PCodeWorkspacePreview.quickLook(url, from: self) {
            previewedLink = true
            isDraggingSelection = false
        } else {
            super.quickLook(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        previewedLink = false
        rowPeek.cancel()
        let wasDwelling = (stickyBottom.mode == .resumingDwell)
        if focusesOnClick { window?.makeFirstResponder(self) }
        if wasDwelling {
            unpinFromBottom()
        }
        let point = convert(event.locationInWindow, from: nil)
        guard let pos = selectionPosition(at: point) else {
            selection = nil
            updateMountedSelectionHighlights()
            return
        }
        isDraggingSelection = true
        dragMoved = false
        selection = PCodeTranscriptSelection(anchor: pos, focus: pos)
        updateMountedSelectionHighlights()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingSelection, var current = selection else { return }
        dragMoved = true
        if stickyBottom.mode == .resumingDwell || stickyBottom.mode == .pausedAway {
            unpinFromBottom()
        }
        if autoscroll(with: event) {
            unpinFromBottom()
        }
        let point = convert(event.locationInWindow, from: nil)
        if let pos = selectionPosition(at: point) {
            current.focus = pos
            selection = current
            updateMountedSelectionHighlights()
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { isDraggingSelection = false }
        if !dragMoved && !previewedLink {
            let point = convert(event.locationInWindow, from: nil)
            if let url = linkURL(at: point) {
                openLink(url, disposition: PCodeLinkDisposition.forClick(event.modifierFlags))
            } else {
                // Plain click with no dragged selection: hand keyboard focus back to the composer.
                selection = nil
                updateMountedSelectionHighlights()
                onReturnFocusToComposer?()
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        rowPeek.cancel()
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Let standard copy/select-all/find shortcuts or Escape (or `q` in the /btw drawer) clear
        // selection; forward ordinary typing back to the docked composer so focus never feels stranded.
        if event.keyCode == 53 || (swallowsQToReturnFocus && mods.isEmpty && event.charactersIgnoringModifiers == "q") {
            selection = nil
            updateMountedSelectionHighlights()
            onReturnFocusToComposer?()
            return
        }
        // Ghostty leaves Edit > Copy without a key equivalent whenever the copy binding is
        // `performable` (its default), so Cmd+C arrives here as a plain key press.
        if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "c" {
                copy(nil)
                return
            }
            if key == "a" {
                selectAll(nil)
                return
            }
        }
        if mods.contains(.command) || mods.contains(.control) {
            super.keyDown(with: event)
            return
        }
        if let onReturnFocusToComposer {
            onReturnFocusToComposer()
            if let target = window?.firstResponder, target !== self {
                target.keyDown(with: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selection.map { !$0.isEmpty } ?? false
        }
        if item.action == #selector(selectAll(_:)) {
            return !items.isEmpty
        }
        if item.action == #selector(copyAnswerMarkdown(_:)) {
            return (item as? NSMenuItem)?.representedObject is String
        }
        if item.action == #selector(editAndForkTurnFromMenu(_:)) {
            return !treeSnapshot.isBusy && onEditAndForkTurn != nil && (item as? NSMenuItem)?.representedObject is String
        }
        if item.action == #selector(branchFromTurnFromMenu(_:)) {
            return !treeSnapshot.isBusy && onBranchFromTurn != nil && (item as? NSMenuItem)?.representedObject is String
        }
        if item.action == #selector(forkSessionFromTurnFromMenu(_:)) {
            return onForkSessionFromTurn != nil && (item as? NSMenuItem)?.representedObject is TurnForkMenuPayload
        }
        if item.action == #selector(showTurnInTreeFromMenu(_:)) {
            return onShowTurnInTree != nil && (item as? NSMenuItem)?.representedObject is String
        }
        if item.action == #selector(setPromptStyleFromMenu(_:)) {
            if let menuItem = item as? NSMenuItem {
                menuItem.state = menuItem.representedObject as? String == promptStyle.rawValue ? .on : .off
            }
            return true
        }
        if item.action == #selector(toggleGroupToolsFromMenu(_:)) {
            if let menuItem = item as? NSMenuItem {
                menuItem.state = groupTools ? .on : .off
            }
            return true
        }
        if item.action == #selector(performFindPanelAction(_:)),
           let finder = textFinder,
           let action = NSTextFinder.Action(rawValue: item.tag)
        {
            return finder.validateAction(action)
        }
        return false
    }

    /// Notify `NSTextFinder` BEFORE mutating `items` so its cache never observes stale state.
    func notifySearchContentWillChange() {
        textFinder?.noteClientStringWillChange()
    }

    /// Clear the cached search index AFTER mutating `items`.
    func invalidateSearchIndex() {
        cachedSearchIndex = nil
    }

    /// Scroll the item at `index` (and optionally `localRange` within it) into the unobstructed
    /// viewport (excluding `bottomContentInset`), unpinning sticky-bottom and mounting views.
    func scrollItemToVisible(at index: Int, localRange: NSRange? = nil) {
        guard layoutEngine.entries.indices.contains(index),
              let scrollView = enclosingScrollView
        else { return }
        finishWidthSettling()
        unpinFromBottom()
        if localRange != nil, let card = items[index].eventCard, card.source != "event_group",
           !eventIsExpanded(items[index]) {
            toggleEvent(id: items[index].id)
        }

        let scrollToY: (CGFloat) -> Void = { targetY in
            let clipHeight = scrollView.contentView.bounds.height
            let maxOriginY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: self.frame.size.height,
                clipHeight: clipHeight,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            let clampedY = min(max(-scrollView.contentInsets.top, targetY), maxOriginY)
            self.isApplyingDocumentHeight = true
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            self.lastClipOriginY = scrollView.contentView.bounds.origin.y
            self.isApplyingDocumentHeight = false
        }

        let unobstructedH = max(1, unobstructedViewportHeight(in: scrollView))
        let initialEntry = layoutEngine.entries[index]
        scrollToY(initialEntry.yOffset - max(0, (unobstructedH - initialEntry.height) * 0.35))
        mountViews(in: pcodeClipViewportRect)

        // After mounting/measuring, refine to the exact match rect (important for long blocks).
        guard layoutEngine.entries.indices.contains(index) else { return }
        if let localRange, localRange.length > 0,
           let firstRect = characterRects(forItemAt: index, localRange: localRange).first
        {
            scrollToY(firstRect.minY - max(0, (unobstructedH - firstRect.height) * 0.35))
            mountViews(in: pcodeClipViewportRect)
        } else {
            let finalEntry = layoutEngine.entries[index]
            if abs(finalEntry.yOffset - initialEntry.yOffset) > 1 {
                scrollToY(finalEntry.yOffset - max(0, (unobstructedH - finalEntry.height) * 0.35))
                mountViews(in: pcodeClipViewportRect)
            }
        }
        updateVisibleTurnIfNeeded()
    }

    /// Return highlight rects in document coordinates for `localRange` within item `index`,
    /// clipped to the row view's visible bounds (so horizontally scrolled code/diff matches stay inside).
    func characterRects(forItemAt index: Int, localRange: NSRange) -> [CGRect] {
        guard items.indices.contains(index), layoutEngine.entries.indices.contains(index) else { return [] }
        let item = items[index]
        if let rowView = mountedViews[item.id],
           let textView = rowView.primaryTextView,
           let textRange = textView.textRange(fromUTF16: localRange)
        {
            // Also clip to the text's own bounds and container (a scrolled code block, a
            // thinking row's streaming tail, or a clamped note) so hidden lines never paint over
            // neighbouring chrome or row padding.
            let container = textView.superview ?? rowView
            let rowClip = rowView.frame
                .intersection(self.convert(container.bounds, from: container))
                .intersection(self.convert(textView.bounds, from: textView))
            var out: [CGRect] = []
            textView.textLayoutManager.enumerateTextSegments(
                in: textRange,
                type: .selection,
                options: []
            ) { _, segFrame, _, _ in
                if segFrame.width > 0 && segFrame.height > 0 {
                    let docRect = self.convert(segFrame, from: textView).intersection(rowClip)
                    if !docRect.isNull && docRect.width > 0 && docRect.height > 0 {
                        out.append(docRect)
                    }
                }
                return true
            }
            if !out.isEmpty { return out }
        }
        let entry = layoutEngine.entries[index]
        let span = rowSpan(at: index)
        return [CGRect(x: span.x, y: entry.yOffset, width: span.width, height: entry.height)]
    }

    /// Accessibility helper to toggle expandable `.tool`, `.toolGroup`, or `.diff` rows.
    func toggleExpansionForAccessibility(id: String) {
        guard let idx = itemIndexByID[id], items.indices.contains(idx) else { return }
        switch items[idx].payload {
        case .prompt:
            toggleEvent(id: id)
        case .tool:
            toggleToolExpansion(id: id)
        case .toolGroup:
            toggleToolGroupExpansion(id: id)
        case .diff:
            toggleDiffExpansion(id: id)
        case .narration:
            toggleNarrationExpansion(id: id)
        case .answerActions(let copyMarkdown):
            guard !copyMarkdown.isEmpty else { return }
            pasteboard.clearContents()
            pasteboard.setString(copyMarkdown, forType: .string)
            if let actionRow = mountedViews[id] as? PCodeAnswerActionsRowView {
                actionRow.copyButton.flashCopied()
            }
        default:
            break
        }
    }

    /// Plain-text string for the current selection (used by `copy(_:)` and unit tests).
    func selectedPlainText() -> String {
        guard let selection, !selection.isEmpty else { return "" }
        // Rendered Markdown keeps a code block or hard break in one paragraph by
        // breaking lines with U+2028; pasted into a shell or editor it must be `\n`.
        return selection.extractText(
            itemCount: items.count,
            separatorBetween: { prev, next in
                if let g1 = items[prev].codeBlockGroupID,
                   let g2 = items[next].codeBlockGroupID,
                   g1 == g2
                {
                    return "\n"
                }
                return "\n\n"
            },
            textForItem: { idx in
                plainTextForCopy(at: idx)
            },
            wholeItemText: { idx in
                if case .narration(let note) = items[idx].payload, !note.isExpanded {
                    return fullPlainTextForNarration(id: items[idx].id, note: note)
                }
                // A whole note copies as written, so a shortened sign-in link copies whole.
                if case .note(let text, _) = items[idx].payload {
                    return text
                }
                return nil
            })
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// Plain text for a collapsed note's full message, matching what copying its expanded rows yields.
    private func fullPlainTextForNarration(id: String, note: PCodeNarrationPayload) -> String? {
        var out = ""
        var prevCodeGroup: String?
        var hasPart = false
        for raw in rawItems where narrationIDByRawItemID[raw.id] == id {
            let piece: String
            let codeGroup: String?
            switch raw.payload {
            case .prose(let markdown, let refDefs, _, _, let indent, _):
                piece = PCodeTranscriptMarkdown.attributedString(
                    forProse: markdown,
                    referenceDefinitions: refDefs,
                    indent: indent,
                    typography: typography,
                    theme: theme).string
                codeGroup = nil
            case .codeBlock(_, let code, _, _, let groupID, _):
                piece = code
                codeGroup = groupID
            case .table(let table):
                piece = table.plainText
                codeGroup = nil
            default:
                continue
            }
            if hasPart {
                let sameCode = (prevCodeGroup != nil && prevCodeGroup == codeGroup)
                out.append(sameCode ? "\n" : "\n\n")
            }
            out.append(piece)
            prevCodeGroup = codeGroup
            hasPart = true
        }
        if hasPart { return out }
        return note.markdown.isEmpty ? nil : note.markdown
    }

    @objc func copy(_ sender: Any?) {
        let copied = selectedPlainText()
        guard !copied.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(copied, forType: .string)
    }

    /// Right-click menu: Copy for the selection, the whole answer's Markdown when the
    /// pointer is on an answer's prose, and Select All.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let clickPoint = convert(event.locationInWindow, from: nil)
        if let url = linkURL(at: clickPoint), PCodeBrowserLinkTarget.isWebLink(url) {
            addLinkItems(for: url, to: menu)
            menu.addItem(.separator())
        }
        if let groupView = mountedViews.values.compactMap({ $0 as? PCodeToolGroupCardView })
            .first(where: { $0.hasInspectAction && $0.frame.contains(clickPoint) })
        {
            let inspectItem = NSMenuItem(
                title: groupView.inspectButton.toolTip ?? "Show in Activity",
                action: #selector(inspectToolGroupFromMenu(_:)),
                keyEquivalent: "")
            inspectItem.target = self
            inspectItem.representedObject = groupView
            menu.addItem(inspectItem)
            menu.addItem(.separator())
        }
        let copyItem = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        if let quote = quoteCopyText(at: clickPoint) {
            let quoteItem = NSMenuItem(
                title: "Copy Quote",
                action: #selector(copyAnswerMarkdown(_:)),
                keyEquivalent: "")
            quoteItem.target = self
            quoteItem.representedObject = quote
            menu.addItem(quoteItem)
        }
        if let markdown = answerMarkdown(at: clickPoint) {
            let answerItem = NSMenuItem(
                title: "Copy Answer as Markdown",
                action: #selector(copyAnswerMarkdown(_:)),
                keyEquivalent: "")
            answerItem.target = self
            answerItem.representedObject = markdown
            menu.addItem(answerItem)
        }
        if hasAnyTurnAction, let turn = turnInfo(at: clickPoint) {
            if turn.isPromptRow, !turn.promptText.isEmpty {
                let copyPromptItem = NSMenuItem(
                    title: "Copy Prompt",
                    action: #selector(copyAnswerMarkdown(_:)),
                    keyEquivalent: "")
                copyPromptItem.target = self
                copyPromptItem.representedObject = turn.promptText
                menu.addItem(copyPromptItem)
            }
            let isBusy = treeSnapshot.isBusy
            let isHead = (treeSnapshot.activeHeadTurnID == turn.turnID)
            let busyTip = "Wait for or cancel the current turn before branching"
            var turnItems: [NSMenuItem] = []
            if turn.isPromptRow {
                if !turn.promptText.isEmpty, onEditAndForkTurn != nil {
                    let editItem = NSMenuItem(
                        title: "Edit Prompt",
                        action: #selector(editAndForkTurnFromMenu(_:)),
                        keyEquivalent: "")
                    editItem.target = self
                    editItem.representedObject = turn.turnID
                    editItem.toolTip = isBusy ? busyTip : "Rewind before this prompt and edit it in the composer"
                    turnItems.append(editItem)
                }
            } else {
                if !isHead, onBranchFromTurn != nil {
                    let branchItem = NSMenuItem(
                        title: "Branch from Here",
                        action: #selector(branchFromTurnFromMenu(_:)),
                        keyEquivalent: "")
                    branchItem.target = self
                    branchItem.representedObject = turn.turnID
                    branchItem.toolTip = isBusy ? busyTip : "Continue from after this answer on a new branch"
                    turnItems.append(branchItem)
                }
            }
            if onForkSessionFromTurn != nil {
                let forkItem = NSMenuItem(
                    title: "Fork into New Session…",
                    action: #selector(forkSessionFromTurnFromMenu(_:)),
                    keyEquivalent: "")
                forkItem.target = self
                forkItem.representedObject = TurnForkMenuPayload(
                    turnID: turn.turnID,
                    turnNumber: treeSnapshot.turnNumberByID[turn.turnID],
                    promptExcerpt: PCodeConversationTurnNode.singleLineExcerpt(turn.promptText, limit: 120))
                turnItems.append(forkItem)
            }
            if onShowTurnInTree != nil {
                let treeItem = NSMenuItem(
                    title: "Show in Tree",
                    action: #selector(showTurnInTreeFromMenu(_:)),
                    keyEquivalent: "")
                treeItem.target = self
                treeItem.representedObject = turn.turnID
                turnItems.append(treeItem)
            }
            if !turnItems.isEmpty {
                menu.addItem(.separator())
                for item in turnItems {
                    menu.addItem(item)
                }
            }
        }
        menu.addItem(.separator())
        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        selectAllItem.target = self
        menu.addItem(selectAllItem)
        menu.addItem(.separator())
        let groupItem = NSMenuItem(
            title: "Group Tool Calls",
            action: #selector(toggleGroupToolsFromMenu(_:)),
            keyEquivalent: "")
        groupItem.target = self
        groupItem.state = groupTools ? .on : .off
        menu.addItem(groupItem)
        let styleMenu = NSMenu()
        for style in PCodePromptStyle.allCases {
            let item = NSMenuItem(
                title: style.title,
                action: #selector(setPromptStyleFromMenu(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = style == promptStyle ? .on : .off
            styleMenu.addItem(item)
        }
        let styleItem = NSMenuItem(title: "Prompt Style", action: nil, keyEquivalent: "")
        styleItem.submenu = styleMenu
        menu.addItem(styleItem)
        return menu
    }

    @objc func setPromptStyleFromMenu(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let style = PCodePromptStyle(rawValue: raw)
        else { return }
        PCodeTranscriptPreferences.shared.promptStyle = style
        promptStyle = style
    }

    @objc func toggleGroupToolsFromMenu(_ sender: Any?) {
        let next = !groupTools
        PCodeTranscriptPreferences.shared.groupTools = next
        if groupTools != next {
            groupTools = next
        }
    }

    @objc private func inspectToolGroupFromMenu(_ sender: Any?) {
        guard let groupView = (sender as? NSMenuItem)?.representedObject as? PCodeToolGroupCardView else {
            return
        }
        groupView.triggerInspect()
    }

    /// The stripped, soft-unwrapped text of the quotable blockquote at `docPoint`, if any
    /// (including trailing slices or nested code blocks of a split blockquote).
    func quoteCopyText(at docPoint: CGPoint) -> String? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx),
              layoutEngine.entries.indices.contains(idx),
              docPoint.y >= layoutEngine.entries[idx].yOffset,
              docPoint.y <= layoutEngine.entries[idx].yOffset + layoutEngine.entries[idx].height
        else { return nil }
        switch items[idx].payload {
        case .prose(_, _, _, _, let indent, let quoteCopyText):
            if let quoteCopyText, !quoteCopyText.isEmpty {
                return quoteCopyText
            }
            guard indent.quoteDepth > 0 else { return nil }
        case .codeBlock(_, _, _, _, _, let indent):
            guard indent.quoteDepth > 0 else { return nil }
        default:
            return nil
        }
        // Walk back through contiguous rows belonging to the same split blockquote to find its
        // entry row's `quoteCopyText`.
        var cursor = idx - 1
        while cursor >= 0 {
            switch items[cursor].payload {
            case .prose(_, _, _, _, let indent, let quoteCopyText):
                guard indent.quoteDepth > 0 else { return nil }
                if let quoteCopyText, !quoteCopyText.isEmpty {
                    return quoteCopyText
                }
            case .codeBlock(_, _, _, _, _, let indent):
                guard indent.quoteDepth > 0 else { return nil }
            default:
                return nil
            }
            cursor -= 1
        }
        return nil
    }

    /// The Markdown source of the answer whose prose or footer is at `docPoint`, if any.
    func answerMarkdown(at docPoint: CGPoint) -> String? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx),
              // `itemIndex(atY:)` clamps to the nearest row; the point must be on it.
              layoutEngine.entries.indices.contains(idx),
              docPoint.y >= layoutEngine.entries[idx].yOffset,
              docPoint.y <= layoutEngine.entries[idx].yOffset + layoutEngine.entries[idx].height
        else { return nil }
        switch items[idx].payload {
        case .prose(_, _, let copyMarkdown, _, _, _):
            guard let copyMarkdown, !copyMarkdown.isEmpty else { return nil }
            return copyMarkdown
        case .answerActions(let copyMarkdown):
            return copyMarkdown.isEmpty ? nil : copyMarkdown
        case .narration(let note):
            // A collapsed note copies the whole message, not just the lines it shows.
            return (note.isExpanded || note.markdown.isEmpty) ? nil : note.markdown
        default:
            return nil
        }
    }

    private final class LinkMenuPayload: NSObject {
        let url: URL
        let disposition: PCodeLinkDisposition?
        init(url: URL, disposition: PCodeLinkDisposition?) {
            self.url = url
            self.disposition = disposition
        }
    }

    /// Where a web link can go, with the click that does the same as each.
    private func addLinkItems(for url: URL, to menu: NSMenu) {
        func add(_ title: String, _ action: Selector, _ payload: Any, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = payload
            if !key.isEmpty { item.toolTip = key }
            menu.addItem(item)
        }
        let inPcode = webLinks.enabled()
        add("Open Link", #selector(openLinkFromMenu(_:)), LinkMenuPayload(url: url, disposition: nil))
        if inPcode, webLinks.session != nil {
            add("Open in Background Tab", #selector(openLinkFromMenu(_:)),
                LinkMenuPayload(url: url, disposition: .background), key: "⌘-click")
            add("Open in Browser", #selector(openLinkFromMenu(_:)),
                LinkMenuPayload(url: url, disposition: .fullWidth), key: "⇧-click")
            add("Open in Session Sidepanel", #selector(openLinkFromMenu(_:)),
                LinkMenuPayload(url: url, disposition: .sessionPreview), key: "⌥-click")
        }
        if inPcode {
            add("Open in Default Browser", #selector(openLinkInDefaultBrowserFromMenu(_:)), url)
        }
        add("Copy Link", #selector(copyAnswerMarkdown(_:)), url.absoluteString)
    }

    @objc private func openLinkFromMenu(_ sender: Any?) {
        guard let payload = (sender as? NSMenuItem)?.representedObject as? LinkMenuPayload else { return }
        openLink(payload.url, disposition: payload.disposition)
    }

    @objc private func openLinkInDefaultBrowserFromMenu(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        // With Pcode the default browser, NSWorkspace would hand it straight back.
        if PCodeSystemURLHandler.isDefaultBrowser {
            PCodeSystemURLHandler.openInOtherBrowser(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func copyAnswerMarkdown(_ sender: Any?) {
        guard let markdown = (sender as? NSMenuItem)?.representedObject as? String else { return }
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }

    private final class TurnForkMenuPayload: NSObject {
        let turnID: String
        let turnNumber: Int?
        let promptExcerpt: String

        init(turnID: String, turnNumber: Int?, promptExcerpt: String) {
            self.turnID = turnID
            self.turnNumber = turnNumber
            self.promptExcerpt = promptExcerpt
        }
    }

    private func turnInfo(at docPoint: CGPoint) -> (turnID: String, promptText: String, isPromptRow: Bool)? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx),
              layoutEngine.entries.indices.contains(idx),
              docPoint.y >= layoutEngine.entries[idx].yOffset,
              docPoint.y <= layoutEngine.entries[idx].yOffset + layoutEngine.entries[idx].height
        else { return nil }
        return owningTurn(forItemAt: idx)
    }

    @objc func editAndForkTurnFromMenu(_ sender: Any?) {
        guard !treeSnapshot.isBusy,
              let turnID = (sender as? NSMenuItem)?.representedObject as? String
        else { return }
        onEditAndForkTurn?(turnID)
    }

    @objc func branchFromTurnFromMenu(_ sender: Any?) {
        guard !treeSnapshot.isBusy,
              let turnID = (sender as? NSMenuItem)?.representedObject as? String
        else { return }
        onBranchFromTurn?(turnID)
    }

    @objc func forkSessionFromTurnFromMenu(_ sender: Any?) {
        guard let payload = (sender as? NSMenuItem)?.representedObject as? TurnForkMenuPayload else { return }
        onForkSessionFromTurn?(payload.turnID, payload.turnNumber, payload.promptExcerpt)
    }

    @objc func showTurnInTreeFromMenu(_ sender: Any?) {
        guard let turnID = (sender as? NSMenuItem)?.representedObject as? String else { return }
        onShowTurnInTree?(turnID)
    }

    override func selectAll(_ sender: Any?) {
        guard let lastIdx = items.indices.last else { return }
        let lastLen = (plainTextForCopy(at: lastIdx) as NSString).length
        selection = PCodeTranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: 0),
            focus: .init(itemIndex: lastIdx, utf16Offset: lastLen))
        updateMountedSelectionHighlights()
    }

    func plainTextForCopy(at index: Int) -> String {
        let item = items[index]
        switch item.payload {
        case .prose(let markdown, let refDefs, _, _, let indent, _):
            return cachedProseAttributedString(
                for: item.id,
                markdown: markdown,
                referenceDefinitions: refDefs,
                indent: indent).string
        case .prompt(let label, let text, let isSide):
            return cachedPromptAttributedString(
                for: item.id,
                label: label,
                text: text,
                isSide: isSide || item.fromSide,
                promptSource: item.promptSource).string
        case .codeBlock(_, let code, _, _, _, _):
            return code
        case .table(let table):
            return table.plainText
        case .tool(let call, let isExpanded):
            return cachedToolAttributedString(for: item.id, call: call, isExpanded: isExpanded).string
        case .toolGroup(let payload):
            return cachedToolGroupAttributedString(for: item.id, payload: payload).string
        case .diff(let payload, let isExpanded):
            return isExpanded
                ? cachedDiffAttributedString(for: item.id, payload: payload).string
                : PCodeDiffCardView.summaryLine(for: payload)
        case .thinking(let thinking):
            return cachedThinkingAttributedString(for: item.id, thinking: thinking).string
        case .note(let text, let tone):
            return cachedNoteAttributedString(for: item.id, text: text, tone: tone).string
        case .status(let status):
            return cachedStatusAttributedString(for: item.id, status: status).string
        case .continuation(let kind):
            return kind.label
        case .answerActions:
            return ""
        case .narration(let note):
            return cachedNarrationAttributedString(for: item.id, payload: note).string
        }
    }

    func selectionPosition(at docPoint: CGPoint) -> PCodeTranscriptSelection.Position? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx)
        else { return nil }
        let id = items[idx].id
        if let rowView = mountedViews[id],
           let offset = rowView.selectionOffset(at: rowView.convert(docPoint, from: self))
        {
            return PCodeTranscriptSelection.Position(itemIndex: idx, utf16Offset: offset)
        }
        let entry = layoutEngine.entries[idx]
        let len = (plainTextForCopy(at: idx) as NSString).length
        let offset = docPoint.y < entry.yOffset + entry.height * 0.5 ? 0 : len
        return PCodeTranscriptSelection.Position(itemIndex: idx, utf16Offset: offset)
    }

    func magnifiedBlock(at point: CGPoint) -> NSAttributedString? {
        guard let index = layoutEngine.itemIndex(atY: point.y), items.indices.contains(index),
              let row = mountedViews[items[index].id], row.frame.contains(point) else { return nil }
        switch items[index].payload {
        case .codeBlock(let language, _, let code, _, _, _):
            // Rows are chunked; any chunk should show the complete fence.
            let font = typography.codeNSFont(scale: typography.codeBlockScale)
            if let tokens = highlighter.cachedTokens(code: code, language: language) {
                return PCodePrismSyntaxHighlighter.attributedString(
                    from: tokens, font: font,
                    palette: .make(background: theme.codeBackground, foreground: theme.foreground),
                    lineHeight: typography.lineHeight(scale: typography.codeBlockScale))
            }
            return NSAttributedString(string: code, attributes: [.font: font, .foregroundColor: theme.foreground])
        case .diff(let payload, _):
            return PCodeDiffCardView.attributedPatch(
                payload.patch, maxLines: .max, typography: typography, theme: theme)
        default:
            return nil
        }
    }

    func linkURL(at docPoint: CGPoint) -> URL? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx),
              let rowView = mountedViews[items[idx].id],
              rowView.frame.contains(docPoint)
        else { return nil }
        return rowView.linkURL(at: rowView.convert(docPoint, from: self))
    }

    private func openLink(_ url: URL, disposition: PCodeLinkDisposition? = nil) {
        if let taskID = PCodeTaskLink.taskID(from: url) {
            onOpenTask?(taskID)
        } else if url.scheme?.lowercased() == "file" {
            if let onInspectFile,
               let target = PCodeExternalEditor.inspectorFileTarget(for: url),
               PCodeExternalEditor.canOpenInInspectorFiles(atPath: target.path)
            {
                onInspectFile(target.path, target.startLine, target.endLine)
                return
            }
            if !PCodeExternalEditor.open(fileURL: url) {
                NSSound.beep()
            }
        } else {
            webLinks.open(url, disposition: disposition)
        }
    }

    private func updateMountedSelectionHighlights() {
        for (id, rowView) in mountedViews {
            guard let idx = itemIndexByID[id] else { continue }
            let len = rowView.selectableTextLength
            rowView.setSelectedRange(selection?.localRange(forItem: idx, utf16Length: len))
        }
        if selection == nil {
            scheduleSectionFoldCheck()
        }
    }

    // MARK: - Attributed String Cache & Height Estimates

    private static func attributedCacheCost(of value: NSAttributedString) -> Int {
        value.length + attributedCacheEntryOverhead
    }

    func cachedAttributedString(for id: String) -> NSAttributedString? {
        if let oversized = oversizedAttributed, oversized.id == id { return oversized.value }
        return attributedCache[id]?.value
    }

    private func storeAttributedCache(_ value: NSAttributedString, for id: String) {
        let cost = Self.attributedCacheCost(of: value)
        // One string bigger than the whole budget would evict everything else, then itself:
        // it gets the single oversized slot instead.
        guard cost <= Self.attributedCacheCostLimit / 4 else {
            removeCachedAttributedValue(for: id)
            // A sweep over rows nobody sees doesn't take the slot from one being read.
            if !isMeasuringOffscreen || oversizedAttributed == nil { oversizedAttributed = (id, value) }
            return
        }
        if oversizedAttributed?.id == id { oversizedAttributed = nil }
        if let old = attributedCache[id] {
            attributedCacheCost -= Self.attributedCacheCost(of: old.value)
        } else if isMeasuringOffscreen, attributedCacheCost + cost > Self.attributedCacheCostLimit {
            // A sweep over the whole transcript fills free room only; evicting would drop the
            // rows near the viewport for rows nobody is looking at.
            return
        }
        attributedCacheSeq &+= 1
        attributedCache[id] = (value, attributedCacheSeq)
        attributedCacheOrder.append((id, attributedCacheSeq))
        attributedCacheCost += cost
        while attributedCacheCost > Self.attributedCacheCostLimit, attributedCacheOrderHead < attributedCacheOrder.count {
            let oldest = attributedCacheOrder[attributedCacheOrderHead]
            attributedCacheOrderHead += 1
            guard let entry = attributedCache[oldest.id], entry.seq == oldest.seq else { continue }
            attributedCache.removeValue(forKey: oldest.id)
            attributedCacheCost -= Self.attributedCacheCost(of: entry.value)
        }
        compactAttributedCacheOrderIfNeeded()
    }

    /// Drop stale order entries once they outnumber live ones, keeping the order list linear in the cache.
    private func compactAttributedCacheOrderIfNeeded() {
        let stale = attributedCacheOrder.count - attributedCache.count
        guard stale > 1024, stale > attributedCache.count else { return }
        attributedCacheOrder = attributedCacheOrder[attributedCacheOrderHead...].filter { entry in
            attributedCache[entry.id]?.seq == entry.seq
        }
        attributedCacheOrderHead = 0
    }

    private func removeAttributedCache(for id: String) {
        naturalWidthCache.removeValue(forKey: id)
        toolTrailingMetaCache.removeValue(forKey: id)
        removeCachedAttributedValue(for: id)
    }

    private func removeCachedAttributedValue(for id: String) {
        if oversizedAttributed?.id == id { oversizedAttributed = nil }
        if let old = attributedCache.removeValue(forKey: id) {
            attributedCacheCost -= Self.attributedCacheCost(of: old.value)
            compactAttributedCacheOrderIfNeeded()
        }
    }

    private func clearAttributedCache(keepingCapacity: Bool = true) {
        attributedCache.removeAll(keepingCapacity: keepingCapacity)
        attributedCacheOrder.removeAll(keepingCapacity: keepingCapacity)
        attributedCacheOrderHead = 0
        attributedCacheCost = 0
        oversizedAttributed = nil
        naturalWidthCache.removeAll(keepingCapacity: keepingCapacity)
        toolTrailingMetaCache.removeAll(keepingCapacity: keepingCapacity)
    }

    /// Kept off screen for later (`PCodeParkedTranscripts`): let go of what a few parked
    /// transcripts would otherwise each hold, namely the mounted row views (TextKit layouts and
    /// layer backing stores), the spare and measuring views, and the parsed text of every row
    /// not on screen. Layout heights, items and the scroll origin stay, so joining a window
    /// again remounts the same rows at the same place (`viewDidMoveToWindow`), re-parsing
    /// nothing at the same width since the rows that were on screen keep their parsed text.
    func releaseCachesForParking() {
        let shownIDs = Set(mountedViews.keys)
        let keptText = shownIDs.compactMap { id in attributedCache[id].map { (id, $0.value) } }
        let keptOversized = oversizedAttributed.flatMap { shownIDs.contains($0.id) ? $0 : nil }
        clearAttributedCache(keepingCapacity: false)
        for (id, value) in keptText { storeAttributedCache(value, for: id) }
        oversizedAttributed = keptOversized
        widthSettleWorkItem?.cancel()
        widthSettleWorkItem = nil
        for view in mountedViews.values {
            view.resetForTranscriptReuse()
            view.removeFromSuperview()
        }
        mountedViews.removeAll()
        appliedStates.removeAll()
        reusePools.removeAll()
        measuringViews.removeAll()
        lastMountedRange = 0..<0
        if window == nil {
            isParkedUnmounted = true
        } else {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// `PCodeToolCardView.trailingMetaText`, memoized per item revision.
    private func cachedToolTrailingMeta(for item: PCodeTranscriptItem, call: PCodePeekToolCall, isExpanded: Bool) -> String? {
        if let cached = toolTrailingMetaCache[item.id], cached.revision == item.revision, cached.isExpanded == isExpanded {
            return cached.meta
        }
        let meta = PCodeToolCardView.trailingMetaText(for: call, isExpanded: isExpanded)
        toolTrailingMetaCache[item.id] = (item.revision, isExpanded, meta)
        return meta
    }

    private static func utf8LineCount(of text: String, cap: Int = Int.max) -> Int {
        var lines = 1
        for byte in text.utf8 where byte == 0x0A {
            lines += 1
            if lines >= cap { return cap }
        }
        return lines
    }

    /// Characters of `scale`-sized prose that fit on one line of the reading column. The
    /// measure is `typography.proseWidth` characters (114 by default) whenever the pane is
    /// wide enough, fewer in a narrow one. Estimates used to assume 72, so every long
    /// paragraph started up to ~1.6× too tall and the document shrank as rows were measured.
    func estimatedCharsPerLine(scale: CGFloat = 1) -> CGFloat {
        var chars = CGFloat(typography.proseWidth)
        if bounds.width > 0 {
            let measure = Self.readingMeasures(for: typography).prose
            let column = columnMetrics(forAvailableWidth: bounds.width)
            // A prose row's text sits inside `textInsetX` on both sides.
            let textWidth = column.proseWidth - PCodeProseRowView.textInsetX * 2
            if measure > 0 { chars *= min(1, textWidth / measure) }
        }
        return max(16, chars / max(0.5, scale))
    }

    /// Lines `text` wraps to at `charsPerLine`, line by line, so lists and short lines each
    /// take a line of their own; a blank line (paragraph break) counts as half a line, about
    /// what paragraph spacing adds. Counts Unicode scalars, with East Asian wide ones (CJK,
    /// Hangul, fullwidth forms, emoji) as two columns. A trailing newline adds nothing.
    static func estimatedLineCount(of text: String, charsPerLine: CGFloat, cap: Int) -> Int {
        let perLine = max(1, Int(charsPerLine))
        let capHalves = cap * 2
        var halfLines = 0
        var run = 0
        func wrappedHalves() -> Int { 2 * ((run + perLine - 1) / perLine) }
        for scalar in text.unicodeScalars {
            if scalar.value == 0x0A {
                halfLines += run == 0 ? 1 : wrappedHalves()
                run = 0
                if halfLines >= capHalves { return cap }
            } else {
                run += isWideScalar(scalar) ? 2 : 1
                // A huge single line needn't be scanned to the end once it fills the cap.
                if halfLines + wrappedHalves() >= capHalves { return cap }
            }
        }
        if run > 0 { halfLines += wrappedHalves() }
        return max(1, min(cap, (halfLines + 1) / 2))
    }

    /// Scalars that take two columns in prose fonts (East Asian wide and fullwidth, emoji).
    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    private func estimatedHeight(for item: PCodeTranscriptItem) -> CGFloat {
        switch item.payload {
        case .tool: return PCodeToolRowHeader.height
        case .toolGroup(let payload):
            let rows = payload.windowEntries.count
            guard rows > 0 else { return PCodeToolGroupCardView.rowHeight }
            return PCodeToolGroupCardView.windowHeight(rowCount: rows, lineHeight: PCodeToolGroupCardView.lineHeight(typography))
        case .note(_, let tone) where tone.isHeading:
            return PCodeToolRowHeader.height
        case .note(let text, _):
            let lines = Self.estimatedLineCount(
                of: text, charsPerLine: estimatedCharsPerLine(scale: PCodeNoteRowView.fontScale), cap: 40)
            return 2 + CGFloat(lines) * typography.lineHeight(scale: PCodeNoteRowView.fontScale)
        case .status: return 24
        case .continuation: return PCodeContinuationRowView.estimatedHeight
        case .answerActions: return PCodeAnswerActionsRowView.rowHeight
        case .narration(let note): return PCodeNarrationRowView.estimatedHeight(for: note, typography: typography)
        case .prompt(let label, let text, let isSide):
            if let card = item.eventCard, card.expanded == toggledEventIDs.contains(item.id) { return 32 }
            let newlineLines = Self.utf8LineCount(of: text, cap: 28)
            let wrappedLines = text.utf8.count / 68 + 1
            let lines = max(1, min(28, max(newlineLines, wrappedLines)))
            let siblingExtra: CGFloat = (!isSide && item.turnID.flatMap({ treeSnapshot.siblingInfoByTurnID[$0] }) != nil)
                ? (PCodePromptRowView.siblingBarGap + PCodePromptRowView.siblingBarHeight)
                : 0
            return (label.isEmpty ? 20 : 28) + CGFloat(lines) * typography.lineHeight() + siblingExtra
        case .prose(let markdown, _, _, _, _, _):
            let lines = Self.estimatedLineCount(of: markdown, charsPerLine: estimatedCharsPerLine(), cap: 40)
            // Plus the row's own `textInsetY` above and below its text, which every prose row has.
            return CGFloat(lines) * typography.lineHeight() + PCodeProseRowView.textInsetY * 2
        case .codeBlock(_, let code, _, let showHeader, _, _):
            let lineCount = Self.utf8LineCount(of: code)
            return (showHeader ? PCodeCodeBlockView.headerHeight : 0) + 20 + CGFloat(lineCount) * typography.lineHeight(scale: typography.codeBlockScale)
        case .table(let table):
            return PCodeTableBlockView.estimatedHeight(for: table, typography: typography)
        case .diff(let diff, let isExpanded):
            guard isExpanded else { return PCodeDiffCardView.headerHeight }
            let lineCount = Self.utf8LineCount(of: diff.patch, cap: 200)
            return PCodeDiffCardView.headerHeight + 40 + CGFloat(lineCount) * typography.lineHeight(scale: typography.codeBlockScale)
        case .thinking(let thinking):
            // Always shown in full, so long thoughts need an honest estimate.
            let lines = Self.estimatedLineCount(
                of: thinking.text,
                charsPerLine: estimatedCharsPerLine(scale: PCodeThinkingCardView.bodyScale),
                cap: 400)
            return PCodeThinkingCardView.verticalPadding * 2
                + CGFloat(lines) * typography.lineHeight(scale: PCodeThinkingCardView.bodyScale)
        }
    }

    private func cachedProseAttributedString(
        for id: String,
        markdown: String,
        referenceDefinitions: String,
        indent: PCodeMarkdownIndent
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeTranscriptMarkdown.attributedString(
            forProse: markdown,
            referenceDefinitions: referenceDefinitions,
            indent: indent,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedPromptAttributedString(
        for id: String,
        label: String,
        text: String,
        isSide: Bool,
        promptSource: String = ""
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        // The event header already owns the source label and worker ID.
        let event = promptSource.isEmpty ? nil : PCodeTranscriptEventCard(source: promptSource, text: text)
        let label = event == nil ? label : ""
        let usesMarkdown = PCodeTranscriptItem.usesMarkdown(forSource: promptSource)
        let labelStyle = NSMutableParagraphStyle()
        let labelLineHeight = typography.lineHeight(scale: 0.82)
        labelStyle.minimumLineHeight = labelLineHeight
        labelStyle.maximumLineHeight = labelLineHeight
        labelStyle.paragraphSpacing = usesMarkdown ? 4 : 2

        var trimmedText = text
        if promptSource.hasPrefix("worker"), let split = text.firstIndex(of: "\n") {
            trimmedText = String(text[text.index(after: split)...])
        }
        while trimmedText.last?.isNewline == true {
            trimmedText.removeLast()
        }

        let out = NSMutableAttributedString()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.proseNSFont(scale: 0.82, weight: typography.weight.nsEmphasisWeight),
            .foregroundColor: isSide ? NSColor.systemOrange : theme.accent,
            .paragraphStyle: labelStyle,
        ]
        // Main prompts carry no label: the card and accent bar already say
        // whose turn it is. A `/btw` inline or agent-authored handoff keeps one
        // to set it apart; the /btw drawer's own prompts drop it.
        if trimmedText.isEmpty {
            out.append(NSAttributedString(string: label, attributes: labelAttrs))
        } else {
            if !label.isEmpty {
                out.append(NSAttributedString(string: label + "\n", attributes: labelAttrs))
            }
            let baseWeight = promptStyle.bodyWeight(base: typography.weight)
            // Slightly stronger slate pill fill on tinted prompt bubbles/bands so inline code stays crisp.
            let codePillFill: NSColor = promptStyle == .bar
                ? theme.inlineCodeFill
                : (theme.isDark
                    ? NSColor(srgbRed: 0.50, green: 0.62, blue: 0.86, alpha: 0.18)
                    : NSColor(srgbRed: 0.22, green: 0.32, blue: 0.52, alpha: 0.10))
            if usesMarkdown {
                out.append(PCodeTranscriptMarkdown.attributedString(
                    forPromptMarkdown: trimmedText,
                    typography: typography,
                    theme: theme,
                    baseWeight: baseWeight,
                    inlineCodeFill: codePillFill))
            } else {
                out.append(PCodeTranscriptMarkdown.attributedString(
                    forHumanPrompt: trimmedText,
                    typography: typography,
                    theme: theme,
                    baseWeight: baseWeight,
                    inlineCodeFill: codePillFill))
            }
        }
        storeAttributedCache(out, for: id)
        return out
    }

    private func cachedToolAttributedString(
        for id: String,
        call: PCodePeekToolCall,
        isExpanded: Bool
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeToolCardView.attributedText(
            for: call,
            isExpanded: isExpanded,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedToolGroupAttributedString(
        for id: String,
        payload: PCodeToolGroupPayload
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeToolGroupCardView.attributedText(
            for: payload,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedNoteAttributedString(
        for id: String,
        text: String,
        tone: PCodeNoteTone
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeNoteRowView.attributedText(
            for: text,
            tone: tone,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedStatusAttributedString(
        for id: String,
        status: PCodePeekTurn.Status
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeStatusRowView.attributedText(
            for: status,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedContinuationAttributedString(
        for id: String,
        kind: PCodeContinuationKind
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeContinuationRowView.attributedText(
            for: kind,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedDiffAttributedString(
        for id: String,
        payload: PCodeDiffPayload
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeDiffCardView.attributedPatch(
            for: payload,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedThinkingAttributedString(
        for id: String,
        thinking: PCodeThinkingPayload
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeThinkingCardView.attributedText(
            for: thinking,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }

    private func cachedNarrationAttributedString(
        for id: String,
        payload: PCodeNarrationPayload
    ) -> NSAttributedString {
        if let cached = cachedAttributedString(for: id) {
            return cached
        }
        let built = PCodeNarrationRowView.attributedText(
            for: payload,
            typography: typography,
            theme: theme)
        storeAttributedCache(built, for: id)
        return built
    }
}
