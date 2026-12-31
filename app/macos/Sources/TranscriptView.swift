import AppKit
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

/// Weak target proxy so `CADisplayLink` never creates a retain cycle with `TranscriptDocumentView`.
private final class DisplayLinkProxy: NSObject {
    weak var target: TranscriptDocumentView?

    init(target: TranscriptDocumentView) {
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
final class TranscriptDocumentView: NSView, NSUserInterfaceValidations, PathLinkResolving, TaskLinkResolving, CommitLinkResolving, VirtualizedDocumentView {
    static let horizontalPadding: CGFloat = 24

    func naturalWidth(for item: TranscriptItem) -> CGFloat {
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

    private func ownNaturalWidth(for item: TranscriptItem) -> CGFloat {
        let measure = naturalMeasure(for: item)
        if let metrics = measure.tableMetrics {
            let measures = Self.readingMeasures(for: typography)
            return TableBlockView.preferredRowWidth(
                metrics, prose: measures.prose - item.leadingIndent(typography: typography), wide: measures.wide)
        }
        return measure.width
    }

    /// `item`'s natural width (and a table's cell metrics), measured once per revision and
    /// typography snapshot, shared by layout and the row's `configure`, so neither measures it again.
    func naturalMeasure(for item: TranscriptItem) -> NaturalMeasure {
        if let cached = naturalWidthCache[item.id],
           cached.revision == item.revision,
           cached.typography == typography {
            return cached.measure
        }
        let measure: NaturalMeasure
        switch item.payload {
        case .codeBlock(_, let code, _, _, _, _):
            measure = NaturalMeasure(width: CodeBlockView.naturalWidth(code: code, typography: typography))
        case .table(let table):
            let metrics = TableBlockView.metrics(table: table, typography: typography, theme: theme)
            measure = NaturalMeasure(width: 0, tableMetrics: metrics)
        case .diff(let payload, _):
            let patch = cachedDiffAttributedString(for: item.id, payload: payload).string
            measure = NaturalMeasure(width: DiffCardView.naturalWidth(patch: patch, typography: typography))
        default:
            measure = NaturalMeasure(width: 0)
        }
        naturalWidthCache[item.id] = (item.revision, typography, measure)
        return measure
    }

    struct AppliedRowState: Equatable {
        let itemID: String
        let revision: UInt64
        let width: CGFloat
        let appearanceGeneration: UInt64
        let canExpandWidth: Bool
        let isWidthExpanded: Bool
        let tableSort: TableSort?
    }

    /// No `oldValue`, so element edits stay in place.
    private(set) var rawItems: [TranscriptItem] = [] {
        didSet { rawItemsMutationCount &+= 1 }
    }
    /// Projects only the live turn when the rows before it are untouched.
    private var incrementalProjector = IncrementalProjector()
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
    var editFold: EditFold?
    private var nextDiffWriteIndex = 0
    private(set) var lastSkippedDisplayComparisons = 0

    /// The scrollbar marks for `items`, once something asks.
    var knownMarks: [TranscriptMark]?
    private(set) var items: [TranscriptItem] = [] {
        // No `oldValue`, so element edits stay in place.
        didSet {
            matchingDisplayPrefix = min(matchingDisplayPrefix, nextDiffWriteIndex)
            nextDiffWriteIndex = 0
            lastMountedState = nil
            knownMarks = nil
            answerRuleRow = (false, nil)
            if items.isEmpty == reportedHasItems { reportedHasItems.toggle(); onHasItemsChange?(reportedHasItems) }
            if sessionAssetsState.onChange != nil { scheduleSessionAssetsRefresh() }
        }
    }
    /// Whether any row shows, as last reported to `onHasItemsChange`.
    private(set) var reportedHasItems = false
    /// Called when the transcript goes from no rows to some, or back.
    var onHasItemsChange: ((Bool) -> Void)?
    let sessionAssetsState = SessionAssetsState()
    var layoutEngine = TranscriptLayoutEngine() { didSet { lastMountedState = nil } }
    /// Whether the view follows its end, and where that puts the scroll origin.
    let following = ScrollFollowing()
    private(set) lazy var textSelection = TranscriptSelectionController(view: .init(
        showSelection: { [weak self] in
            self?.updateMountedSelectionHighlights()
            self?.placeAskButton()
        },
        selectedTextChanged: { [weak self] in
            guard let self, window != nil else { return }
            NSAccessibility.post(element: self, notification: .selectedTextChanged)
        }))
    /// Puts selected text above the composer to ask about it; nil where no composer takes it.
    var onAskAbout: ((ComposerQuote) -> Void)?
    /// Keeps a page open in the side panel.
    var onShowPage: ((URL) -> Void)?
    /// Offers that beside a selection made with the mouse, while there is one.
    var askButton: SelectionAskButton?
    /// The mouse went down where letting go may quote a question.
    var pressMayAsk = false
    /// The text whose question the pointer is on.
    weak var questionHover: TextKit2BlockView?
    /// A click on a question, until it is known not to start a double click.
    var questionClick: Task<Void, Never>?
    let find = TranscriptFind()
    var accessibilityRowProxies: [String: TranscriptAccessibilityRowElement] = [:]
    /// Called on plain click or non-navigation typing to hand keyboard focus back to the composer.
    var onReturnFocusToComposer: (() -> Void)?
    var onInspectDiff: ((_ callID: String, _ path: String) -> Void)?
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)?
    /// Directories that relative paths written in the transcript resolve against (the
    /// session's working directory); with none, only absolute and `~/` paths become links.
    var pathLinkBaseDirectoriesProvider: (() -> [String])?
    var pathLinkBaseDirectories: [String] { pathLinkBaseDirectoriesProvider?() ?? [] }
    let imagePreviews = MarkdownImage.Previews()
    /// Whether a task ID written in the transcript names a task on the session's project
    /// board; with none, task IDs stay plain text.
    var taskLinkExists: ((_ taskID: String) -> Bool)?
    func hasTaskLink(id: String) -> Bool { taskLinkExists?(id) ?? false }
    /// Opens the diff of a commit whose hash was clicked; with none, hashes stay plain text.
    var onOpenCommit: ((_ hash: String) -> Void)?
    func hasCommitLink(hash: String) -> Bool {
        guard onOpenCommit != nil, let directory = pathLinkBaseDirectories.first else { return false }
        return CommitLookup.shared.isKnown(hash, in: directory)
    }
    /// What hovering a link in an answer can show (`LinkPeek.swift`).
    var linkPeekSources = LinkPeekSources()
    /// A running background job's latest output, asked for while its peek is open.
    var jobTail: @MainActor (String) async -> HostControlRPC.JobTail? = { _ in nil }
    /// The link the pointer rests on, or whose card is showing.
    var linkPeekTarget: LinkPeekTarget?
    var linkPeekTask: Task<Void, Never>?
    /// Which references in the answers on screen name something real.
    let references = TranscriptReferences()
    /// Opens a backlog task's detail sheet for a clicked task ID.
    var onOpenTask: ((_ taskID: String) -> Void)?
    var onOpenEvent: ((_ source: String, _ target: String, _ messageID: String?) -> Void)?
    var onInspectAgent: ((_ callID: String) -> Void)?
    /// Open or close a sub-agent's card in the split below; false when there is none to open.
    /// Without this (or with that answer) the row expands in place.
    var onToggleAgentCard: ((_ callID: String) -> Bool)?
    /// The sub-agents whose cards the reader has open, kept in step with the split.
    var openAgentCards: Set<String> = []
    var openAgentCardsSubscription: AnyCancellable?
    var onInspectCommand: ((_ callID: String, _ command: String) -> Void)?
    /// In the `/btw` drawer, `q` hands focus back to the composer without forwarding `q` (`btw_tail`).
    var swallowsQToReturnFocus = false
    /// When `true` (default), consecutive settled tools/edits fold into an expandable summary pill
    /// above any currently running tools.
    var groupTools: Bool = TranscriptPreferences.shared.groupTools {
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
    var demoteNotes: Bool = TranscriptPreferences.shared.demoteNotes {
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
    /// When `true` (default), a finished turn's work folds into one row above its answer.
    var foldsFinishedWork: Bool = TranscriptPreferences.shared.foldFinishedWork {
        didSet {
            guard foldsFinishedWork != oldValue else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [], foldSnapshot: nil, animateShift: true, settlePresentationToggle: true,
                turnFolds: .all)
            // The rows may not have changed (Find already shows them all).
            positionAnswerRule()
        }
    }
    /// When `true` (default), sections of a turn fold into their headlines as it moves on.
    var foldsSections: Bool = TranscriptPreferences.shared.foldSections {
        didSet {
            guard foldsSections != oldValue else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [], foldSnapshot: nil, animateShift: true, settlePresentationToggle: true,
                turnFolds: .all)
        }
    }
    /// The Find bar is up.
    var isFinding = false { didSet { unfoldsForFind = isFinding && findScope == .everything } }

    var findScope = FindScope.saved {
        didSet {
            guard findScope != oldValue else { return }
            find.contentWillChange()
            find.contentDidChange()
            unfoldsForFind = isFinding && findScope == .everything
            (enclosingScrollView as? TranscriptScrollView)?.refreshFindForScopeChange()
        }
    }

    /// Finished work is unfolded so Find can read it.
    private var unfoldsForFind = false {
        didSet {
            guard unfoldsForFind != oldValue, foldsFinishedWork else { return }
            // Closing it leaves the turn the reader ended up in open.
            unfoldsForFind ? syncProjectedItems(revealNewIDs: [], foldSnapshot: nil) : foldFinishedTurns()
        }
    }

    /// When `true` (default), a thought folds to a two-line preview once the model moves on.
    var foldsThoughts: Bool = TranscriptPreferences.shared.foldThoughts {
        didSet {
            guard foldsThoughts != oldValue else { return }
            relayThoughts()
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, settlePresentationToggle: true)
        }
    }
    /// The latest thought, open until the model moves on from it (`restAwakeThought`).
    var awakeThoughtID: String?
    var stepHandoff: StepHandoff = .stored

    /// Whether thinking rows show (pcode's `show_thinking`; a live pane follows its host).
    /// Hidden rows stay in `rawItems`, so showing them again needs no replay.
    private var animateShowThinkingChanges = true
    var showThinking: Bool = ThinkingVisibility.loadDefaultFromPreferences() {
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
    var promptStyle: PromptStyle = TranscriptPreferences.shared.promptStyle {
        didSet {
            guard promptStyle != oldValue else { return }
            appearanceGeneration &+= 1
            clearAttributedCache()
            if following.followsBottom {
                settlingAtTrueBottom {
                    layoutEngine.invalidateAllMeasurements()
                    remountVisibleViews()
                }
            } else {
                following.dropSlack()
                layoutEngine.invalidateAllMeasurements()
                remountVisibleViews()
            }
        }
    }

    var typography: TypographySnapshot
    var theme: TranscriptTheme
    var highlighter: any SyntaxHighlighter

    private(set) var mountedViews: [String: any TranscriptRowHosting] = [:] {
        didSet { lastMountedState = nil }
    }
    var appliedStates: [String: AppliedRowState] = [:] {
        didSet { lastMountedState = nil }
    }
    private(set) var rawItemIndexByID: [String: Int] = [:]
    var itemIndexByID: [String: Int] = [:]
    /// What is open, held open or folded.
    let folding = TranscriptFolding()
    var autoExpand = TranscriptPreferences.shared.autoExpand {
        didSet {
            guard autoExpand != oldValue, groupTools else { return }
            clearActiveFoldGhostLayers()
            syncProjectedItems(
                revealNewIDs: [], foldSnapshot: nil, animateShift: false,
                settlePresentationToggle: true, bypassCommandSectionHolds: true)
        }
    }
    /// Each row of a demoted message, mapped to the `.narration` row standing in for it.
    private var narrationIDByRawItemID: [String: String] = [:]
    /// How long settled cards keep their running look and their own row before they fold.
    let cardHolds = CardHolds()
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
    private var groupIDByRawItemID: [String: String] = [:]
    /// Rows kept taller than their content so answer text below never moves up.
    let shrinkHolds = ShrinkHolds()
    var activeFoldGhostLayers: [CALayer] = []
    private var reusePools: [TranscriptItem.Kind: [any TranscriptRowHosting]] = [:]
    /// Parked with its row views let go (`releaseCachesForParking`): nothing mounts until it
    /// joins a window again, which remounts the rows in view.
    private(set) var isParkedUnmounted = false
    /// Parsed row text by item ID. Entries are dropped when their item changes
    /// (`removeAttributedCache`) or the look does (`clearAttributedCache`).
    let attributedCache = AttributedStringCache()
    /// Collapsed tool rows' trailing metadata (`"j7 · 12 lines"`) by item ID and revision, so
    /// remounting skips the output line count and summary regex.
    private var toolTrailingMetaCache: [String: (revision: UInt64, isExpanded: Bool, meta: String?)] = [:]
    struct NaturalMeasure {
        let width: CGFloat
        var tableMetrics: TableMetrics?
    }
    /// `naturalMeasure` per item ID, valid for that revision and typography; invalidated with the attributed cache.
    /// Code rows that were on screen while their block was still being written.
    var draftedCodeIDs: Set<String> = []
    /// Top-level blocks the reader expanded inline past the prose column (`codeBlockGroupID ?? id`).
    var expandedRowWidths: Set<String> = []
    /// How the reader sorted a table, by row (`TableSorting`).
    var tableSorts: [String: TableSort] = [:]
    /// The table with a heading under the pointer.
    weak var headingHover: TableBlockView?
    /// The drawing with a box under the pointer.
    weak var boxHover: DrawingView?
    /// Two-image comparisons auto-promoted from slider to side-by-side on inline expand.
    var autoSideBySideOnExpand: Set<String> = []
    private var naturalWidthCache: [String: (revision: UInt64, typography: TypographySnapshot, measure: NaturalMeasure)] = [:]
    private var appearanceGeneration: UInt64 = 0
    private var lastContentWidth: CGFloat = 0
    private var lastClipOriginY: CGFloat = 0
    private var lastReconciledClipHeight: CGFloat = 0
    /// Set while `reloadHistory` replays a conversation into `rawItems`.
    private(set) var isReloadingHistory = false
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
    private var lastMountedRange: Range<Int> = 0..<0
    private var isApplyingDocumentHeight = false
    var hoveredItemID: String?
    /// Dwell-to-peek on collapsed rows (`RowPeek.swift`).
    lazy var rowPeek: RowPeekScheduler = {
        let scheduler = RowPeekScheduler()
        scheduler.onShow = { [weak self] id in self?.showRowPeek(for: id) }
        scheduler.onHide = { [weak self] in self?.hideRowPeek() }
        scheduler.onActiveChange = { [weak self] active in self?.setRowPeekEventMonitor(active: active) }
        return scheduler
    }()
    var rowPeekView: RowPeekView?
    /// The shown peek's row as it was when the peek opened (`validateRowPeek`).
    var rowPeekShownState: (id: String, revision: UInt64, frame: CGRect)?
    /// Open commands showing all of their text rather than its end (`CommandCard`).
    var fullCommandIDs: Set<String> = []
    /// Asks for the output of the open rows' running jobs (`followOpenJobs`).
    var openJobsTask: Task<Void, Never>?
    /// Closes the peek on any click or key press in the window while one is pending or shown.
    var rowPeekEventMonitor: Any?
    private var liveRunningTimer: Timer?
    var runningToolIDs: Set<String> = []

    /// The turn and message being written, and the rows they become.
    let liveTurn = LiveTurn()
    /// The rows still typing out, and how fast and in what look they do.
    let reveals = TranscriptReveals()
    /// Prompts that just arrived. They come in whole rather than typing out.
    private(set) var promptArrivals = PromptArrivals()
    /// A running command's output is live too, and background jobs outlast their turn.
    private var followsLiveOutput: Bool { liveTurn.isStreaming || !runningToolIDs.isEmpty }
    private var lastDisplayLinkTargetTimestamp: CFTimeInterval?
    /// The turns, where unread rows start and the jumps still waiting to be made.
    let places = TranscriptPlaces()
    var onReturnToPreviousVisibilityChanged: ((Bool) -> Void)?
    /// The guides joining expanded sub-agents and the live heading to the rows under them
    /// (`NestingGuides`). In the document from the first guide on.
    private let nestingGuideLayer = NestingGuideLayer()
    var shownNestingGuides: [NestingGuides.Guide] { nestingGuideLayer.guides }
    /// The `appearanceGeneration` the guides were last coloured for.
    private var nestingGuideAppearance: UInt64?
    /// The session search match whose words are marked, until the reader clicks.
    var searchMark: SearchMatch? {
        didSet {
            guard searchMark != oldValue else { return }
            lastMountedState = nil
            updateSearchMarks()
        }
    }
    /// The user scrolled (wheel, trackpad or the jump control) to the transcript's end.
    var onUserScrolledToEnd: (() -> Void)?
    /// The reader is about to jump elsewhere in this transcript, for Back to return from.
    var onWillJump: (() -> Void)?
    private var displayLink: CADisplayLink?
    /// True while `stepDisplayLink` scrolls the clip view itself. The glide remounts
    /// right after when the mounted range moved, so `prepareContent` skips its own pass,
    /// which otherwise walked every mounted row on each 120 Hz frame of a stream.
    private var isGlideScrolling = false
    private weak var activityMonitor: WindowActivityMonitor?
    private var activityToken: UUID?
    private var windowActivity: WindowActivityState = .active
    /// One of several transcripts streaming at once that the reader only glances at. Each
    /// tick commits the whole window, so these take fewer of them.
    var isGlanced = false {
        didSet {
            guard isGlanced != oldValue else { return }
            displayLink?.preferredFrameRateRange = Self.displayLinkFrameRate(for: windowActivity, glanced: isGlanced)
        }
    }
    private var trackingArea: NSTrackingArea?

    /// Whether this pane is currently focused and visible to the user (defaults to `true` for standalone views).
    private(set) var isPaneActive: Bool = true
    /// An unfocused or partially covered pane can still be read. Only an invisible one
    /// can leave a streaming row's last painted revision in place indefinitely.
    private var isPaneOnScreen = true
    private var deferredThinkingID: String?
    private var thinkingLayoutWork: DispatchWorkItem?
    /// Invoked whenever the "Jump to bottom" control visibility should change.
    var onJumpToBottomVisibilityChanged: ((Bool) -> Void)?
    /// Invoked whenever the smooth-scroll conveyor glide starts or settles (drives bottom-edge dissolve).
    var onSmoothGlideActiveChanged: ((Bool) -> Void)?
    /// The rows' total height whenever it changes, for an embedder that sizes itself to
    /// its content (an inspector card's transcript) instead of filling a pane.
    var onContentHeightChange: ((CGFloat) -> Void)?
    private var lastReportedContentHeight: CGFloat = -1
    /// Invoked whenever the turn visible near the top of the viewport changes (drives Tree scroll-spy).
    var onVisibleTurnChanged: ((String?) -> Void)?
    /// False while a live Peek shows this transcript: a click there must not take the
    /// keyboard from the selected session.
    var focusesOnClick = true
    /// Right-click menu and the turn actions on rows, with the callbacks and tree state behind them.
    private(set) lazy var menus = TranscriptMenus(view: .init(
        copyText: { [weak self] text in self?.textSelection.copy(text) },
        openLink: { [weak self] url in self?.openLink(url) },
        promptStyle: { [weak self] in self?.promptStyle ?? TranscriptPreferences.shared.promptStyle },
        setPromptStyle: { [weak self] style in self?.promptStyle = style },
        groupTools: { [weak self] in self?.groupTools ?? TranscriptPreferences.shared.groupTools },
        setGroupTools: { [weak self] grouped in self?.groupTools = grouped },
        askAboutSelection: { [weak self] in self?.askAboutSelection() }))
    /// True while either the reveal queue or the 120Hz smooth-scroll conveyor has active work.
    var isStreamingAnimationActive: Bool {
        reveals.isActive || following.isGliding
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    init(
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        highlighter: any SyntaxHighlighter = PrismSyntaxHighlighter.shared
    ) {
        self.typography = typography
        self.theme = theme
        self.highlighter = highlighter
        super.init(frame: .zero)
        wantsLayer = true
        autoresizingMask = [.width]
        reveals.onLookChange = { [weak self] in
            guard let self else { return }
            for rowView in mountedViews.values { applyRevealLook(to: rowView.primaryTextView) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopDisplayLink()
        stopLiveRunningTimer()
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
                // The SwiftUI footer and agents section handle their own controls.
                if current === resultFooterView || current === agentsTailView { return hit }
                if current is NSButton || current is NSScroller {
                    return current
                }
                if current is HorizontalBlockScrollView {
                    return current
                }
                if current is AnswerPlayerView || current is TranscriptControl { return hit }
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
            if following.isGliding, following.followsBottom {
                applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
            }
            stopGliding()
            stopDisplayLink()
            stopLiveRunningTimer()
            cancelThinkingLayout()
            widthSettleWorkItem?.cancel()
            widthSettleWorkItem = nil
            cardHolds.cancelFoldTimer()
            tickerRefreshToken &+= 1
            flushDeferredSettles()
            if following.mode == .resumingDwell {
                following.paneLeft()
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
            let monitor = WindowActivityMonitor.forWindow(window)
            activityMonitor = monitor
            activityToken = monitor.addObserver(owner: self) { [weak self] state in
                guard let self else { return }
                self.windowActivity = state
                self.displayLink?.preferredFrameRateRange = Self.displayLinkFrameRate(for: state, glanced: self.isGlanced)
                if state.isVisible { self.flushThinkingLayout() }
            }
            layoutEngine.backingScale = window.backingScaleFactor
            if isStreamingAnimationActive {
                ensureDisplayLinkRunning()
            }
            syncLiveRunningTimer()
            schedule(cardHolds.resumeFoldTimer())
            // Parked rows were let go (`releaseCachesForParking`): mount them again where they
            // were. Heights and scroll origin were kept, so each row remeasures to the height it
            // already has and nothing on screen moves.
            // After a width change off screen the rows rewrap, so a pinned view settles at the
            // true bottom as `setFrameSize` would have had it still been mounted.
            if isParkedUnmounted {
                isParkedUnmounted = false
                if isWidthSettling && following.followsBottom {
                    settlingAtTrueBottom { mountViews(in: pcodeClipViewportRect) }
                } else {
                    mountViews(in: pcodeClipViewportRect)
                }
                // Detaching can discard the last queued tree update. A parked view
                // resumes without reloading history, so report its viewport again.
                places.forgetShownTurn()
                updateVisibleTurnIfNeeded()
            }
            // A width change that left with the view settles now it can mount the overscan band.
            if isWidthSettling { noteWidthChanged() }
            // History loaded before joining a window (e.g. a Peek card) never got to schedule.
            scheduleOffscreenMeasuring()
        }
    }

    private func trackRunningState(for item: TranscriptItem) {
        if case .tool(let call, _) = item.payload, call.isRunning && (call.startedAt != nil || call.isBackgroundJob) {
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
        followOpenJobs()
        for id in runningToolIDs {
            (mountedViews[id] as? ToolCardView)?.updateLiveElapsed(now: now)
        }
    }

    private func stopLiveRunningTimer() {
        liveRunningTimer?.invalidate()
        liveRunningTimer = nil
        openJobsTask?.cancel()
        openJobsTask = nil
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
        var question: AnswerQuestion?, heading: TableHeading?, box: BoxInDrawing?
        defer {
            hoverBox(box)
            hoverQuestion(question)
            hoverHeading(heading)
        }
        // Resting on a scrollable peek keeps it (and its row's hover) open.
        if isPointerOverRowPeek(event.locationInWindow) {
            updateRowPeekHover(at: convert(event.locationInWindow, from: nil))
            NSCursor.arrow.set()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        updateHover(at: point)
        let superPoint = superview?.convert(event.locationInWindow, from: nil) ?? point
        if let hit = super.hitTest(superPoint), hit is NSButton || hit is NSScroller {
            if let prompt = hit.superview as? PromptRowView, prompt.isThreadLink, hit === prompt.eventDisclosure {
                NSCursor.pointingHand.set()
            } else if let disclosure = hit as? DisclosureHeaderButton,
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
        } else if let found = answerQuestion(at: point) {
            question = found
            NSCursor.pointingHand.set()
        } else if let found = tableHeading(at: point) {
            heading = found
            NSCursor.pointingHand.set()
        } else if let found = drawingBox(at: point) {
            box = found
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
        defer { updateRowPeekHover(at: point) }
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
        hoverQuestion(nil)
        hoverHeading(nil)
        hoverBox(nil)
        setHoveredItemID(nil)
    }

    override func mouseExited(with event: NSEvent) {
        clearRowHover()
        rowPeek.hoverChanged(to: nil)
        NSCursor.arrow.set()
    }

    // MARK: Row secondary actions (hover controls and accessibility)

    /// A tool row's inspect action: the file it read, or the command. A sub-agent has none, as
    /// the row itself opens its card.
    func toolInspectAction(itemID: String, call: PeekToolCall) -> (() -> Void)? {
        guard !call.isDelegate else { return nil }
        let rawCallID = Self.callID(ofRow: itemID)
        if ReadFileReference.isInspectableFileTool(call.name),
           let ref = ReadFileReference.parse(detail: call.detail),
           let onInspectFile {
            return { [weak self] in self?.rowPeek.cancel(); onInspectFile(ref.path, ref.startLine, ref.endLine) }
        }
        if InspectorCommandsStore.isActivityTool(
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
        item: TranscriptItem,
        payload: ToolGroupPayload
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
            return ({ [weak self] in self?.rowPeek.cancel(); onInspectAgent(parentCallID) }, "Show in Sub-agent Overview")
        }
        guard let onInspectCommand else { return nil }
        func isActivity(_ call: PeekToolCall) -> Bool {
            InspectorCommandsStore.isActivityTool(
                name: call.name,
                command: call.command,
                toolKind: call.toolKind,
                isBackgroundJob: call.isBackgroundJob)
        }
        let target = payload.entries.last(where: { entry in
            if case .tool(let call) = entry.content { return isActivity(call) && call.failedAsCommand }
            return false
        }) ?? payload.entries.last(where: { entry in
            if case .tool(let call) = entry.content { return isActivity(call) }
            return false
        })
        guard let target, case .tool(let call) = target.content else { return nil }
        let rawCallID = target.id.hasPrefix("call-") ? String(target.id.dropFirst(5)) : target.id
        return ({ [weak self] in self?.rowPeek.cancel(); onInspectCommand(rawCallID, call.command) }, "Show in Activity")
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
        case .prose:
            if let row = mountedViews[item.id] as? ProseRowView {
                for button in row.imageButtons {
                    let name = button.file.lastPathComponent
                    if button.isShowing {
                        actions.append(action(button.clickName) { [weak button] in button?.performClick(nil) })
                        if let other = button.otherAction { actions.append(action(other.name, other.perform)) }
                        if onAskAbout != nil {
                            actions.append(action("Add \(name) to message") { [weak button] in button?.askAbout() })
                        }
                    }
                    if button.canExpand {
                        let verb = button.preview.isExpanded ? "Shrink" : "Expand"
                        actions.append(action("\(verb) \(name) in answer") { [weak button] in button?.onToggleExpanded?() })
                    }
                    actions.append(action("Copy path for \(name)", copy(button.file.path)))
                }
            }
            if let index = indexOfItem(id: item.id) {
                for question in answerQuestions(at: index) {
                    actions.append(action("Add “\(question.text)” to message") { [weak self] in self?.ask(about: question) })
                }
            }
        case .table(let table):
            actions += tableSortActions(for: table, row: item.id).map(action)
            if let chart = ChartSpec(table: table) {
                actions.append(action(TableBlockView.chartActionTitle) { [weak self] in
                    guard let self else { return }
                    WorkspacePreview.showChart(chart, theme: theme, from: self)
                })
            }
            let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
            let column = columnMetrics(forAvailableWidth: availableWidth)
            if canExpandRowWidth(for: item, column: column) {
                let title = isWidthExpanded(item) ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
                actions.append(action(title) { [weak self] in self?.toggleRowWidth(for: item.id) })
            }
        case .prompt:
            if let card = item.eventCard, card.isRelay, let open = onOpenEvent {
                let target = eventTarget(of: item)
                actions.append(action(card.action) { open(card.source, target, nil) })
            }
            if let promptRow = mountedViews[item.id] as? PromptRowView {
                actions += promptRow.quoteStack.namedActions.map(action)
                actions += promptRow.lineCards.namedActions.map(action)
            }
        case .codeBlock where item.figure != nil:
            actions += (mountedViews[item.id] as? FigureRowView)?.namedActions.map(action) ?? []
            actions += drawingBoxes(inRow: item.id).map { box in
                action("Add “\(box.box.name)” to message") { [weak self] in self?.ask(about: box) }
            }
        case .codeBlock(_, _, _, let showHeader, _, _):
            let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
            let column = columnMetrics(forAvailableWidth: availableWidth)
            if showHeader, canExpandRowWidth(for: item, column: column) {
                let title = isWidthExpanded(item) ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
                actions.append(action(title) { [weak self] in self?.toggleRowWidth(for: item.id) })
            }
        case .tool(let call, let isExpanded):
            if let inspect = toolInspectAction(itemID: item.id, call: call) {
                let name = ReadFileReference.isInspectableFileTool(call.name)
                    ? "Open file in Inspector"
                    : "Open command in Inspector"
                actions.append(action(name, inspect))
            }
            if isExpanded, CommandCard.applies(to: call), CommandCard.hidesText(call) {
                let title = fullCommandIDs.contains(item.id) ? "Show less" : "Show all"
                actions.append(action(title) { [weak self] in self?.toggleFullCommand(id: item.id) })
            }
            let text = CommandCard.applies(to: call)
                ? CommandCard.copyText(for: call)
                : (!call.output.isEmpty ? call.output : call.summaryText)
            if !text.isEmpty { actions.append(action("Copy", copy(text))) }
        case .toolGroup(let payload):
            if let inspect = groupInspectAction(at: index, item: item, payload: payload) {
                actions.append(action(inspect.tooltip, inspect.action))
            }
        case .diff(let payload, let isExpanded):
            if let inspect = diffInspectAction(payload: payload) {
                actions.append(action("Open diff in Inspector", inspect))
            }
            if isExpanded {
                let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
                let column = columnMetrics(forAvailableWidth: availableWidth)
                if canExpandRowWidth(for: item, column: column) {
                    let title = isWidthExpanded(item) ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle
                    actions.append(action(title) { [weak self] in self?.toggleRowWidth(for: item.id) })
                }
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

    func mountedRow(forItemID id: String) -> (any TranscriptRowHosting)? {
        mountedViews[id]
    }

    /// Whether `row` is waiting behind a curtain for its turn to be shown, or part way through
    /// it. Not one whose words are swept in, which hides nothing else in the row.
    func isUncovering(_ row: NSView) -> Bool {
        mountedViews.contains { $0.value === row && reveals.state(of: $0.key)?.style == .curtain }
    }

    func item(withID id: String) -> TranscriptItem? {
        guard let index = itemIndexByID[id], items.indices.contains(index) else { return nil }
        return items[index]
    }

    /// Replace all transcript items (e.g. when opening Peek or loading history).
    /// Settled history gets no reveal animation.
    func setItems(_ newItems: [TranscriptItem], pinToBottom: Bool) {
        setItems(newItems, precomputedProjection: nil, pinToBottom: pinToBottom)
    }

    /// Replace all transcript items with a history pre-reduced (and optionally pre-projected)
    /// off the main thread. Never publishes an empty frame while swapping rows.
    func setPreparedHistory(
        _ prepared: PreparedHistory,
        showThinking thinking: Bool? = nil,
        pinToBottom: Bool = true
    ) {
        liveTurn.continueNumbering(turns: prepared.streamingTurnCounter, messages: prepared.streamingMessageCounter)
        folding.turnElapsed = prepared.turnElapsed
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
        revealUnread()
    }

    private func setItems(
        _ newItems: [TranscriptItem],
        precomputedProjection: ToolGrouper.Projection?,
        pinToBottom: Bool
    ) {
        rowPeek.cancel()
        find.contentWillChange()
        folding.reset()
        cardHolds.reset(showing: newItems, at: CACurrentMediaTime())
        tickerDwellByRowID.removeAll(keepingCapacity: false)
        tickerRefreshToken &+= 1
        cancelThinkingLayout()
        deferredThinkingID = nil
        shrinkHolds.rowsReplaced()
        awakeThoughtID = nil
        clearActiveFoldGhostLayers()
        // A wholesale replace projects everything itself.
        projectionPending = false
        rawItems = newItems
        editFoldRowsReplaced(by: newItems)
        following.dropSlack()
        rebuildRawItemIndexMap()
        let inputs = folding.inputs(in: foldContext)
        let projection = precomputedProjection.map(inputs.finishing) ?? projectRawItems(inputs)
        var projectedItems = projection.items
        if precomputedProjection == nil {
            Self.normalizeStackedToolSpacings(&projectedItems)
        }
        placeLiveHeading(in: &projectedItems)
        _ = foldRowsBelowEdit(in: &projectedItems)
        items = projectedItems
        groupIDByRawItemID = projection.groupIDByRawItemID
        narrationIDByRawItemID = projection.narrationIDByRawItemID
        rebuildItemIndexMap()
        find.contentDidChange()
        accessibilityRowProxies.removeAll(keepingCapacity: false)
        textSelection.rowsReplaced()
        hoveredItemID = nil
        liveTurn.rowsReplaced()
        reveals.rowsReplaced()
        draftedCodeIDs.removeAll(keepingCapacity: false)
        fullCommandIDs.removeAll(keepingCapacity: true)
        openJobsTask?.cancel()
        openJobsTask = nil
        for id in autoSideBySideOnExpand {
            imagePreviews.clearChosen(row: id)
        }
        expandedRowWidths.removeAll(keepingCapacity: false)
        tableSorts.removeAll(keepingCapacity: false)
        autoSideBySideOnExpand.removeAll(keepingCapacity: false)
        following.rowsReplaced(passing: pinToBottom ? latestAnswerID : nil)
        reportGlide()
        refreshJumpToBottomVisibility()
        clearAttributedCache()
        stopDisplayLink()
        recycleAllMountedViews()
        lastMountedRange = 0..<0

        layoutEngine.backingScale = window?.backingScaleFactor ?? 2
        let estimator = heightEstimator
        let estimates = items.map { item in
            (id: item.id, estimatedHeight: estimator.height(for: item), spacingAfter: item.spacingAfter)
        }
        layoutEngine.reset(items: estimates)

        if pinToBottom {
            following.pin(isPaneActive: isPaneActive)
        } else {
            following.unpin()
        }
        refreshJumpToBottomVisibility()

        refitEditFold()
        let width = max(1, enclosingScrollView?.contentSize.width ?? bounds.width)
        lastContentWidth = width
        if pinToBottom {
            settleAtTrueBottom()
        } else {
            applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: false, allowSmoothGlide: false)
            if let scrollView = enclosingScrollView {
                moveClip(to: CGPoint(x: 0, y: -scrollView.contentInsets.top), in: scrollView)
            }
            mountViews(in: pcodeClipViewportRect)
        }
        runningToolIDs.removeAll(keepingCapacity: true)
        for item in items {
            if case .tool(let call, _) = item.payload, call.isRunning && (call.startedAt != nil || call.isBackgroundJob) {
                runningToolIDs.insert(item.id)
            }
        }
        syncLiveRunningTimer()
        places.forgetShownTurn()
        updateVisibleTurnIfNeeded()
    }

    /// Keep the visible rows (including their scroll position and nonempty state) until
    /// the replacement is ready. Replay can write directly to the displayed items and
    /// layout engine, so batching projection alone doesn't isolate it from the old rows.
    func replaceHostHistory(showThinking thinking: Bool?, replay: (TranscriptDocumentView) -> Void) {
        guard !items.isEmpty else {
            if let thinking { setShowThinking(thinking, animate: false) }
            reloadHistory { replay(self) }
            return
        }
        let staging = TranscriptDocumentView(typography: typography, theme: theme, highlighter: highlighter)
        staging.isReloadingHistory = true
        staging.liveTurn.continueNumbering(turns: liveTurn.turnCount, messages: liveTurn.messageCount)
        staging.showThinking = thinking ?? showThinking
        staging.groupTools = groupTools
        staging.autoExpand = autoExpand
        staging.demoteNotes = demoteNotes
        staging.foldsFinishedWork = foldsFinishedWork
        staging.foldsSections = foldsSections
        replay(staging)

        liveTurn.continueNumbering(turns: staging.liveTurn.turnCount, messages: staging.liveTurn.messageCount)
        folding.turnElapsed = staging.folding.turnElapsed
        isReloadingHistory = true
        setShowThinking(staging.showThinking, animate: false)
        isReloadingHistory = false
        setItems(staging.rawItems, pinToBottom: true)
        scrollToBottomAndPin()
        revealUnread()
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
    func flushPendingProjection() {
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
        revealUnread()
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
        places.turnsCleared()
        for (idx, item) in items.enumerated() {
            indexDisplayItem(item, at: idx)
        }
    }

    private func indexDisplayItem(_ item: TranscriptItem, at index: Int) {
        itemIndexByID[item.id] = index
        if let tid = item.turnID, !tid.isEmpty {
            places.noteTurn(tid, at: index)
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
        in list: inout [TranscriptItem],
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
                list[i] = TranscriptItem(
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
                list[idx] = TranscriptItem(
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
    func applyTreeSnapshot(_ snapshot: TranscriptTreeSnapshot) {
        let snapshotChanged = menus.treeSnapshot != snapshot
        menus.treeSnapshot = snapshot
        let reconciled = reconcilePromptTurnIDsCore(
            snapshot.activePromptTurnIDs,
            continuationsByPromptTurnID: snapshot.continuationsByPromptTurnID)
        if snapshotChanged || reconciled {
            invalidateTurnActionRowStates()
        }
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
        if folding.isGroupOpen(id) { return true }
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
            if let lastRawIdx, let idx = rawItemIndexByID[itemID], !toolRuns.areInSameRun(idx, lastRawIdx) {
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
        _ item: TranscriptItem,
        insertAt: Int? = nil,
        reveal: Bool = false
    ) -> Int {
        // A revealed change may be held back against the rows on screen: make them current.
        if reveal { flushPendingProjection() }
        if item.kind == .prompt { promptArrivals.takeOver(item.id) }
        if let shownAt = deferSettleIfTooSoon(item, reveal: reveal) {
            return shownAt
        }
        let index = applyUpsert(item, insertAt: insertAt, reveal: reveal)
        // A tool call after a held answer makes it narration (folded or not): follow again.
        if following.isHoldingAnswer, Narration.isToolLike(item) {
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

    /// Hold back a settle that would cut a row's running look short, returning the row's display
    /// index, or nil when `item` should be applied now.
    private func deferSettleIfTooSoon(_ item: TranscriptItem, reveal: Bool) -> Int? {
        let rawIdx = rawItemIndexByID[item.id]
        let timing = cardHolds.deferSettle(
            item, isLive: reveal && !isReloadingHistory && window != nil,
            isDrawnRunning: rawIdx.map { ToolGrouper.isActive(rawItems[$0]) } ?? false,
            at: CACurrentMediaTime())
        switch timing {
        case .applyNow:
            return nil
        case .keptWaiting:
            break
        case .startedWaiting(let timer):
            if let rawIdx { freezeLiveClock(ofRawItemAt: rawIdx, settlingAs: item) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timer.delay) { [weak self] in
                guard let self, self.cardHolds.isCurrent(timer) else { return }
                self.applyDeferredSettle(id: timer.id)
            }
        }
        return displayIndex(ofRawItemID: item.id)
    }

    /// While a finished call is still drawn as running, its clock shows the time it took
    /// rather than counting on past it (and then jumping back when the row settles).
    private func freezeLiveClock(ofRawItemAt rawIdx: Int, settlingAs settled: TranscriptItem) {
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
        let drawn = rawItemIndexByID[id].map { rawItems[$0] }
        guard let settled = cardHolds.takeDeferredSettle(id, replacing: drawn) else { return }
        applyUpsert(settled, insertAt: nil, reveal: true)
    }

    /// Settle every row still held in its running look, oldest first: the turn is over (or
    /// was cancelled), and nothing should look as if it were still working.
    func flushDeferredSettles() {
        let waiting = cardHolds.deferredIDs.sorted {
            (rawItemIndexByID[$0] ?? Int.max) < (rawItemIndexByID[$1] ?? Int.max)
        }
        for id in waiting {
            applyDeferredSettle(id: id)
        }
    }

    private func schedule(_ timer: CardHolds.FoldTimer?) {
        guard let timer else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + timer.delay) { [weak self] in
            guard let self, self.cardHolds.isCurrent(timer) else { return }
            self.foldHeldOpenCards(sparingRecent: true)
        }
    }

    @discardableResult
    private func applyUpsert(
        _ item: TranscriptItem,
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
                rawItems[rawIdx] = TranscriptItem(
                    id: item.id,
                    payload: item.payload,
                    spacingAfter: item.spacingAfter,
                    revision: bumpedRev,
                    depth: item.depth, turnID: item.turnID,
                    isMainTurnPrompt: item.isMainTurnPrompt, promptSource: item.promptSource)
                return rawIdx
            }
            return insertRawItem(item, at: insertAt)
        }
        let isNewRow = existingRawIdx == nil
        // Looked up while the step it ends is still on display.
        let endingStep = reveal && foldSettings.foldsStepsNow && EarlierSteps.startsStep(item)
            && (isNewRow || rawItems[existingRawIdx!].isWordlessTitle == true)
            ? EarlierSteps.current(in: items) : nil
        let restedThoughtID = isNewRow && Self.movesOnFromThought(item)
            ? restAwakeThought(redraws: !(foldSettings.foldsStepsNow && item.kind == .thinking)) : nil
        // Usually it folded away with its step; if not, it still has to take its look.
        defer {
            if item.kind == .thinking, let restedThoughtID, let index = itemIndexByID[restedThoughtID] {
                relayRestedThought(at: index)
            }
        }
        if item.kind == .thinking, existingRawIdx.map({ $0 == rawItems.count - 1 }) ?? (insertAt == nil) {
            awakeThoughtID = item.id
        }
        let existingRaw = existingRawIdx.map { rawItems[$0] }
        let wasActiveBefore = existingRaw.map { ToolGrouper.isActive($0) } ?? false
        let isActiveAfter = ToolGrouper.isActive(item)
        let isGroupableItem = ToolGrouper.isGroupable(item) || (existingRaw.map { ToolGrouper.isGroupable($0) } ?? false)

        let now = CACurrentMediaTime()
        if isActiveAfter && !wasActiveBefore {
            cardHolds.started(item.id, at: now)
        }
        // A nested call settles in place inside its parent's window: no hold, ghost or pulse.
        let isNested = item.depth > 0
        // A call that settles as a background job keeps its own row (`ToolGrouper.isGroupable`):
        // it folds nowhere, so it has nothing to wait for or animate towards.
        var settlesLive = reveal && isGroupableItem && !isNested && wasActiveBefore && !isActiveAfter
            && ToolGrouper.isGroupable(item)
        let settlesInExpandedGroup = settlesLive && groupTools && isInOpenGroup(rawIndex: existingRawIdx)
        var foldingBatchIDs: [String] = []
        if !isActiveAfter {
            cardHolds.stoppedRunning(item.id)
            if settlesLive, groupTools, !settlesInExpandedGroup, cardHolds.minimumLiveCardSeconds > 0,
               let existingRawIdx {
                let settlement = cardHolds.settled(item.id, rawIndex: existingRawIdx, at: now, in: foldContext)
                schedule(settlement.timer)
                (settlesLive, foldingBatchIDs) = (settlement.foldsNow, settlement.batchIDs)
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
            rawItems[rawIdx] = TranscriptItem(
                id: item.id,
                payload: item.payload,
                spacingAfter: item.spacingAfter,
                revision: bumpedRev,
                depth: item.depth, turnID: item.turnID,
                isMainTurnPrompt: item.isMainTurnPrompt, promptSource: item.promptSource)
            finalRawIdx = rawIdx
        } else {
            finalRawIdx = insertRawItem(item, at: insertAt)
        }

        // Hidden thinking lives only in `rawItems` until the preference changes.
        if item.kind == .thinking && !showThinking {
            return max(0, items.count - 1)
        }

        // Work or a thought after the text: the live heading goes back to it.
        if existingRawIdx == nil, item.depth == 0, Narration.isToolLike(item) || liveTurn.message == nil {
            textFlow.stop()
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
        let hasRawNestedChildren = groupTools && toolRuns.hasNestedChildren(at: finalRawIdx)

        // Fast path: ungrouped mode, OR non-groupable item appended at tail / updated in place.
        // Hidden thinking makes display indices differ from raw ones, so positional inserts re-project.
        // Anything folded into a group (a window's nested delegate, say) re-projects, so the
        // group's summary sees the change even while its own row is shown expanded.
        // A new tool-like row can demote the message above it, so it always re-projects.
        // Even before their first nested call, delegates contribute to a sibling heading.
        // A background job starting or settling changes where its stretch lists it
        // (`ToolGrouper.sectionStretches`); its output streaming in does not.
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
                || (demoteNotes && existingRawIdx == nil && Narration.isToolLike(item))
                // A new step folds the ones before it.
                || (isNewRow && foldSettings.foldsStepsNow && EarlierSteps.startsStep(item))
                // A title joins the steps above it, and leaves them if it is written out after all.
                || item.isWordlessTitle != existingRaw?.isWordlessTitle
        }
        // A new row, or a thought ending, can move the live heading.
        let movesLiveHeading = isTurnLive
            && (existingRaw.map { $0.isStreamingThought != item.isStreamingThought } ?? true)
        if editFold == nil && !movesLiveHeading && !item.hasWorkerPrompt && item.promptSource != "job" &&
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
        let pulseRawID: String? = (settlesLive && !settlesInExpandedGroup && ToolGrouper.isGroupable(item))
            ? item.id
            : foldingBatchIDs.last
        let parentSettledWithChildren = reveal && hasRawNestedChildren && wasActiveBefore && !isActiveAfter
        // If a parent settled before its last running nested child, animate the shift when
        // that child settles and collapses the nested group's 1-line preview.
        let nestedSettledLive = reveal && isNested && wasActiveBefore && !isActiveAfter
        if let endingStep, endingStep.thoughtID != item.id {
            startStep(item.id, foldingAway: endingStep, revealIDs: revealIDs)
            return itemIndexByID[item.id] ?? max(0, items.count - 1)
        }
        syncProjectedItems(
            revealNewIDs: revealIDs,
            foldSnapshot: foldSnapshot,
            pulseForRawItemID: pulseRawID,
            animateShift: (settlesLive && !settlesInExpandedGroup) || !foldingBatchIDs.isEmpty || parentSettledWithChildren || nestedSettledLive
                // A listed row gliding from the running tail into its section.
                || (reveal && listedRowChangedState && existingRawIdx != nil))
        return itemIndexByID[item.id] ?? (groupIDByRawItemID[item.id].flatMap { itemIndexByID[$0] } ?? max(0, items.count - 1))
    }

    /// Project with a new step at the end, tucking the one before it into the row of earlier
    /// steps in the same motion.
    private func startStep(
        _ id: String, foldingAway step: (thoughtID: String, rowIDs: [String], groupID: String), revealIDs: Set<String>
    ) {
        let folding = captureCollapseSnapshot(forGroupID: step.groupID, childIDs: step.rowIDs).map {
            FoldSnapshot(
                targetGroupID: $0.targetGroupID, rawItemID: step.thoughtID, contentLayer: $0.contentLayer,
                originTopY: $0.originTopY, originBottomY: $0.originBottomY)
        }
        func sync(leavingRoomUnder thoughtID: String? = nil) {
            syncProjectedItems(
                revealNewIDs: revealIDs, foldSnapshot: folding, animateShift: true, leavingRoomUnder: thoughtID)
        }
        switch stepHandoff {
        case .rise: sync()
        case .slide where following.followsBottom: settlingAtTrueBottom { sync() }
        case .slide: sync()
        case .gap: sync(leavingRoomUnder: id)
        }
    }

    /// Insert a new row into `rawItems` (at the end without `insertAt`) and return its index.
    private func insertRawItem(_ item: TranscriptItem, at insertAt: Int?) -> Int {
        let targetIdx = insertAt.map { min(max(0, $0), rawItems.count) } ?? rawItems.count
        noteRawItemsMutation(from: targetIdx)
        if targetIdx == rawItems.count {
            rawItems.append(item)
            rawItemIndexByID[item.id] = targetIdx
        } else {
            rawItems.insert(item, at: targetIdx)
            // Only rows at or after the insert point move. Nested calls land inside their
            // parent's window near the tail, so this stays cheap where a full rebuild per
            // insert made replaying a sub-agent-heavy history quadratic.
            for idx in targetIdx..<rawItems.count {
                rawItemIndexByID[rawItems[idx].id] = idx
            }
        }
        return targetIdx
    }

    /// True when `rawItems[rawIndex]` belongs to a groupable run whose owning group is currently
    /// expanded, so settling keeps the row visible in place at `depth + 1` instead of folding.
    private func isInOpenGroup(rawIndex: Int?) -> Bool {
        rawIndex.map { folding.groupShowingRow(at: $0, in: foldContext) != nil } ?? false
    }

    private var toolRuns: ToolRuns { ToolRuns(rows: rawItems, hidesThinking: !showThinking, owners: groupIDByRawItemID) }

    private var foldSettings: FoldContext.Settings {
        .init(
            groupTools: groupTools, showThinking: showThinking, demoteNotes: demoteNotes,
            autoExpand: autoExpand, foldsFinishedWork: foldsFinishedWork, foldsSections: foldsSections,
            foldsThoughts: foldsThoughts, isFinding: unfoldsForFind)
    }

    /// What folding decides from, as things stand now.
    var foldContext: FoldContext {
        FoldContext(
            settings: foldSettings,
            runs: toolRuns,
            rawIndexByID: rawItemIndexByID,
            rows: items,
            indexByID: itemIndexByID,
            entries: layoutEngine.entries,
            groupIDByRawItemID: groupIDByRawItemID,
            narrationIDByRawItemID: narrationIDByRawItemID,
            heldCardIDs: cardHolds.heldIDs,
            viewport: enclosingScrollView?.contentView.bounds,
            heldAnswerTop: { [unowned self] in heldAnswerTopLeavingRoomForWork() },
            selectedRows: textSelection.selection.map {
                min($0.anchor.itemIndex, $0.focus.itemIndex)...max($0.anchor.itemIndex, $0.focus.itemIndex)
            },
            followsBottom: following.followsBottom,
            isScrolledBack: following.mode == .userScrolledUp && !following.isHoldingAnswer,
            wouldMoveVisibleAnswer: { [unowned self] in foldWouldMoveVisibleAnswer($0) })
    }

    private func projectRawItems(_ inputs: ProjectionInputs) -> ToolGrouper.Projection {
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

    // MARK: Folding finished work

    /// Fold the section a new message is about to follow, and any held above it, into their
    /// headlines. The message isn't there yet, so the rows shrink at the end of the
    /// transcript, where nothing has to move.
    private func closeWorkSection(beforeMessage messageID: String) {
        guard foldSettings.foldsSectionsNow, !isReloadingHistory else { return }
        flushPendingProjection()
        guard let section = folding.sectionEnding(beforeMessage: messageID, in: foldContext) else { return }
        // Held sections that are out of view go first, on their own, so that the scroll
        // position can make up for exactly them.
        if folding.canFoldHeldSection(in: foldContext) { foldFinishedTurns() }
        let rowIDs = itemIndexByID[section.firstRowID].map { items[$0...].map(\.id) } ?? []
        let snapshot = captureCollapseSnapshot(forGroupID: section.id, childIDs: rowIDs)
        syncProjectedItems(
            revealNewIDs: [], foldSnapshot: snapshot, animateShift: true, turnFolds: .endOfSection(section.id))
    }

    /// Fold the finished turns whose work is out of the reader's way.
    private func foldFinishedTurns() {
        guard foldsFinishedWork, !isReloadingHistory else { return }
        flushPendingProjection()
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, turnFolds: .clearOfReader)
    }

    /// Time the turn being replayed, or the live one now ending.
    func noteTurnElapsed(_ seconds: Double) {
        if let id = TurnWork.latestTurnID(in: rawItems) { folding.turnElapsed[id] = seconds }
    }

    private var isSectionFoldCheckDeferred: Bool {
        following.isLiveScrolling || inLiveResize || isWidthSettling
            || following.isSettling || isStreamingAnimationActive
    }

    /// Scrolling can take held commands out of the reader's way with nothing re-projecting,
    /// so look again once this layout pass is over (projecting inside one would re-enter it).
    private func scheduleSectionFoldCheck(after delay: TimeInterval = 0) {
        guard folding.wantsCheck(in: foldContext) else { return }
        folding.checkScheduled()
        let effectiveDelay = (delay > 0 || isSectionFoldCheckDeferred) ? max(delay, 0.15) : 0
        let work: () -> Void = { [weak self] in
            guard let self else { return }
            self.folding.checkStarted()
            guard !self.isReloadingHistory, self.projectionBatchDepth == 0,
                  self.folding.wantsCheck(in: self.foldContext)
            else { return }
            if self.isSectionFoldCheckDeferred {
                self.scheduleSectionFoldCheck(after: 0.15)
                return
            }
            if self.folding.canFoldHeldWork(in: self.foldContext) { self.foldFinishedTurns() }
            let commands = self.folding.heldCommandFolds(in: self.foldContext)
            guard commands.anyCanFold else { return }
            self.syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: commands.anyOnScreen)
        }
        if effectiveDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Fold every held-open card into its group, in one motion: prose is about to stream below
    /// (which must not jump upward seconds later) or the turn ended.
    func flushHeldOpenToolFolds() {
        foldHeldOpenCards(sparingRecent: false)
    }

    /// Fold the held-open cards that may fold into their group, in one motion.
    private func foldHeldOpenCards(sparingRecent: Bool) {
        guard cardHolds.beginFold() else { return }
        flushPendingProjection()
        let foldingIDs = takeFoldableCards(sparingRecent: sparingRecent)
        guard !foldingIDs.isEmpty else { return }
        syncProjectedItems(
            revealNewIDs: [],
            foldSnapshot: captureFoldSnapshot(forRawItemIDs: foldingIDs),
            pulseForRawItemID: foldingIDs.last,
            animateShift: true)
    }

    private func takeFoldableCards(sparingRecent: Bool) -> [String] {
        let context = foldContext
        let foldable = cardHolds.takeFoldable(
            sparingRecent: sparingRecent, at: CACurrentMediaTime(), in: context,
            isInOpenGroup: { folding.groupShowingRow(at: $0, in: context) != nil })
        schedule(foldable.timer)
        return foldable.ids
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
            return ShrinkHolds.answerTextVisible(
                below: rowIdx, rows: items, entries: layoutEngine.entries,
                viewportTop: viewport.minY, viewportHeight: viewport.height)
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

    @discardableResult
    private func upsertDisplayItemDirectly(
        _ item: TranscriptItem,
        insertAt: Int?,
        reveal: Bool
    ) -> Int {
        find.contentWillChange()
        if let existingIdx = itemIndexByID[item.id] {
            let existing = items[existingIdx]
            removeAttributedCache(for: item.id)
            dropSelection(inSortedTable: existing, at: existingIdx, becoming: item)
            if existing.kind == item.kind {
                // In grouped mode, projection may have assigned this row a stretch's trailing
                // spacing or stacked 0pt gap; preserve that across in-place content updates.
                let spacingAfter = groupTools ? existing.spacingAfter : item.spacingAfter
                items[existingIdx] = TranscriptItem(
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
            find.contentDidChange()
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
        let selectionEndpoints = targetIdx < items.count ? textSelection.endpoints(in: items) : nil
        let estHeight = heightEstimator.height(for: item)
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
        find.contentDidChange()
        if let selectionEndpoints { restoreSelection(selectionEndpoints) }

        if reveal {
            startRevealIfNeeded(for: item, estimatedHeight: estHeight)
        }
        if following.mode == .userScrolledUp {
            noteUnread()
        }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
        trackRunningState(for: item)
        return targetIdx
    }

    /// Bring the rows on display in line with a changed `editFold`.
    func reprojectForEditFold() {
        matchingDisplayPrefix = 0
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, settlePresentationToggle: true, isUserToggle: true)
    }

    /// Project `rawItems` again and bring the rows on display in line with the result: first
    /// work out what changed (`TranscriptChange`), then apply and animate it.
    ///
    /// The order below matters. Everything read "before" (motion, selection, anchors, saved
    /// heights) is captured while rows and layout are still the old ones; the scroll origin
    /// is corrected before any row mounts; motion comes last, measured from where rows ended up.
    private func syncProjectedItems(
        revealNewIDs: Set<String>,
        foldSnapshot: FoldSnapshot?,
        pulseForRawItemID: String? = nil,
        animateShift: Bool = false,
        animateExpandedGroupID: String? = nil,
        settlePresentationToggle: Bool = false,
        isUserToggle: Bool = false,
        bypassCommandSectionHolds: Bool = false,
        inheritSplitWorkGroupOpenState: Bool = false,
        turnFolds: TranscriptFolding.TurnFolds = .none,
        leavingRoomUnder roomThoughtID: String? = nil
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
        let projection = folding.project(
            in: foldContext, turnFolds: turnFolds, bypassCommandSectionHolds: bypassCommandSectionHolds,
            inheritSplitWorkGroupOpenState: inheritSplitWorkGroupOpenState, pulsingRow: pulseForRawItemID,
            run: { projectRawItems($0) })

        let oldNarrationMap = narrationIDByRawItemID
        var newItems = projection.items
        let firstHeld = holdTickers(in: &newItems)
        let headingStart = captureLiveHeadingStart()
        let headingTop = liveHeadingID.flatMap { itemIndexByID[$0] }.map { layoutEngine.entries[$0].yOffset }
        placeLiveHeading(in: &newItems)
        if let row = foldRowsBelowEdit(in: &newItems) { matchingDisplayPrefix = min(matchingDisplayPrefix, row) }
        Self.normalizeStackedToolSpacings(&newItems)
        groupIDByRawItemID = projection.groupIDByRawItemID
        narrationIDByRawItemID = projection.narrationIDByRawItemID

        let change = displayChange(to: newItems, firstHeld: firstHeld)
        if change.isEmpty { return updateLiveHeading() }

        // Bulk presentation toggles (`showThinking`, `groupTools`) are not live streaming folds:
        // drop the slack so hiding rows never leaves the viewport stranded in blank space,
        // and settle pinned views directly at the true bottom without a multi-screen glide.
        let settles = settlePresentationToggle && following.followsBottom
        if settlePresentationToggle { following.dropSlack() }
        if settles { following.beginSettling() }
        defer { if settles { following.endSettling() } }

        let motionStart = captureMotionStart(rowFrames: animateShift || animateExpandedGroupID != nil)
        let selectionEndpoints = textSelection.endpoints(in: items)
        let anchor = scrolledUpAnchor(
            for: change, newItems: newItems, oldNarrationMap: oldNarrationMap,
            prefersAnswerText: !isUserToggle && !settlePresentationToggle)
        let pinnedTailTop = settlePresentationToggle ? nil : self.pinnedTailTop(ifOffscreen: change)

        find.contentWillChange()
        forgetReplacedRows(change, newItems: newItems)
        if change.isInPlace {
            updateRowsInPlace(change, newItems: newItems)
        } else {
            replaceRows(change, newItems: newItems)
        }
        rebuildItemIndexMap()
        find.contentDidChange()
        restoreSelection(selectionEndpoints)
        compensateScroll(for: change, anchor: anchor, pinnedTailTop: pinnedTailTop)

        trackChangedRows(change.newRows, revealNewIDs: revealNewIDs)
        syncLiveRunningTimer()
        if !revealNewIDs.isEmpty && following.mode == .userScrolledUp {
            noteUnread()
        }

        mountViews(in: pcodeClipViewportRect)
        // Only now do the rows above have the heights they keep.
        if let headingTop, let index = roomThoughtID.flatMap({ itemIndexByID[$0] }) {
            let entry = layoutEngine.entries[index]
            layoutEngine.reserveHeight(at: index, headingTop - entry.yOffset - entry.spacingAfter)
            mountViews(in: pcodeClipViewportRect)
        }
        if !settlePresentationToggle {
            markUnreadIfOverflowedWhilePaused()
        }

        // A finished call names itself, a group the reader closed names the group.
        let motion: Motion.Glide = foldSnapshot?.rawItemID == nil ? .fold : .liveFold
        if let motionStart {
            animateChange(
                change, from: motionStart, foldSnapshot: foldSnapshot, expandedGroupID: animateExpandedGroupID, motion)
        }
        if let headingStart { glideLiveHeading(from: headingStart, motion) }
        followGlides(newRows: revealNewIDs)
    }

    // MARK: Working out a projection's change

    /// Compare `newItems` with the rows on display, skipping the prefix already proven to
    /// match (`matchingDisplayPrefix`) and recording how far the next comparison may skip.
    private func displayChange(to newItems: [TranscriptItem], firstHeld: Int?) -> TranscriptChange {
        // Ticker dwell can change even if projection inputs didn't. Never skip a held row
        // (or its spacing predecessor) on either side of the comparison.
        let stableLimit = firstHeld.map { max(0, $0 - 1) } ?? newItems.count
        var knownPrefix = min(matchingDisplayPrefix, stableLimit)
        lastSkippedDisplayComparisons = knownPrefix
        #if DEBUG
        if IncrementalProjector.verifiesAgainstFullProjection {
            for i in 0..<knownPrefix where !TranscriptChange.rowsMatch(items[i], newItems[i]) {
                IncrementalProjector.recordMismatch("display prefix differs at \(i)")
                knownPrefix = i
                break
            }
        }
        #endif
        let change = TranscriptChange(from: items, to: newItems, knownPrefix: knownPrefix)
        matchingDisplayPrefix = min(change.prefix, stableLimit)
        return change
    }

    /// The anchor that keeps visible content still when scrolled up, so layout mutations above
    /// the viewport don't jump it; nil while the view follows the bottom.
    private func scrolledUpAnchor(
        for change: TranscriptChange,
        newItems: [TranscriptItem],
        oldNarrationMap: [String: String],
        prefersAnswerText: Bool
    ) -> TranscriptAnchor? {
        guard !following.followsBottom,
              let scrollView = enclosingScrollView,
              !layoutEngine.entries.isEmpty
        else { return nil }
        let viewport = scrollView.contentView.bounds
        let visible = layoutEngine.visibleRange(
            in: CGRect(x: 0, y: viewport.origin.y, width: 1, height: max(1, viewport.height)))
        var search = TranscriptAnchorSearch(
            newIDs: Set(newItems.map(\.id)),
            groupIDByRawItemID: groupIDByRawItemID,
            narrationIDByRawItemID: narrationIDByRawItemID,
            oldNarrationIDByRawItemID: oldNarrationMap,
            rawItems: rawItems)
        // For automatic re-projections (settling a job into its section, folding a tool),
        // anchor on visible answer text below the changed range when scrolled up so
        // rows reordering above it can never pull the reader's prose upward.
        return search.anchor(
            in: items,
            entries: layoutEngine.entries,
            visible: visible,
            viewportTop: viewport.origin.y,
            answerTextFrom: prefersAnswerText ? change.oldRows.upperBound : nil)
    }

    /// While pinned to the bottom, a mutation wholly above the viewport shifts every
    /// visible suffix row without moving the viewport origin unless we report the shift
    /// to `applyDocumentHeight` as `pinnedShiftAbove` (otherwise a shrink turns into
    /// bottom slack and pulls visible answer text upward). This is where that suffix starts.
    private func pinnedTailTop(ifOffscreen change: TranscriptChange) -> CGFloat? {
        guard following.followsBottom, let scrollView = enclosingScrollView else { return nil }
        return change.tailTop(ifAbove: scrollView.contentView.bounds.origin.y, in: layoutEngine.entries)
    }

    // MARK: Applying a projection's change

    /// Put the selection back on its text once `items` and `itemIndexByID` have changed.
    private func restoreSelection(_ endpoints: TranscriptSelection.Endpoints?) {
        textSelection.restore(
            endpoints, rowCount: items.count, rowIndex: { itemIndexByID[$0] }, textLength: copyTextLength(at:))
    }

    /// Drop everything cached or mounted for the rows a change replaces. A row that stays in
    /// the changed range keeps its view, which updates in place when it next mounts.
    private func forgetReplacedRows(_ change: TranscriptChange, newItems: [TranscriptItem]) {
        let newIDs = Set(newItems[change.newRows].map(\.id))
        for idx in change.oldRows {
            if change.isInPlace, TranscriptChange.rowsMatch(items[idx], newItems[idx]) { continue }
            let oldID = items[idx].id
            removeAttributedCache(for: oldID)
            if !newIDs.contains(oldID) {
                reveals.forget(oldID)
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
    }

    /// The layout of a replaced row, for the same row to start from at its new index.
    private struct SavedRowLayout {
        let entry: TranscriptLayoutEngine.Entry
        let kind: TranscriptItem.Kind
    }

    private func savedLayouts(of rows: Range<Int>) -> [String: SavedRowLayout] {
        var layouts: [String: SavedRowLayout] = [:]
        for idx in rows where layoutEngine.entries.indices.contains(idx) {
            layouts[items[idx].id] = SavedRowLayout(entry: layoutEngine.entries[idx], kind: items[idx].kind)
        }
        return layouts
    }

    /// Apply a change that leaves the row count alone, touching only the rows that differ.
    private func updateRowsInPlace(_ change: TranscriptChange, newItems: [TranscriptItem]) {
        let oldLayouts = savedLayouts(of: change.oldRows)
        for idx in change.newRows {
            switch TranscriptChange.rowUpdate(from: items[idx], to: newItems[idx]) {
            case .keep:
                continue
            case .update(let item):
                nextDiffWriteIndex = idx
                items[idx] = item
                layoutEngine.updateSpacingAfter(at: idx, spacingAfter: item.spacingAfter)
                if mountedViews[item.id] == nil { layoutEngine.markUnmeasured(at: idx) }
            case .replace(let item):
                nextDiffWriteIndex = idx
                items[idx] = item
                if let saved = oldLayouts[item.id], saved.kind == item.kind {
                    layoutEngine.replaceEntry(
                        at: idx,
                        id: item.id,
                        height: saved.entry.height,
                        spacingAfter: item.spacingAfter,
                        measured: saved.entry.isMeasured,
                        minHeight: saved.entry.minHeight)
                } else {
                    layoutEngine.replaceEntry(at: idx, id: item.id, spacingAfter: item.spacingAfter)
                }
            }
        }
    }

    /// Apply a change that adds or removes rows. Rows that were on display keep their height.
    private func replaceRows(_ change: TranscriptChange, newItems: [TranscriptItem]) {
        let oldLayouts = savedLayouts(of: change.oldRows)
        var oldProjectedByID: [String: TranscriptItem] = [:]
        for old in items[change.oldRows] where old.isProjectionOnly {
            oldProjectedByID[old.id] = old
        }
        for idx in change.oldRows.reversed() {
            layoutEngine.remove(at: idx)
        }
        nextDiffWriteIndex = change.prefix
        items.replaceSubrange(change.oldRows, with: newItems[change.newRows])
        for idx in change.newRows {
            var it = items[idx]
            if let old = oldProjectedByID[it.id], !TranscriptChange.rowsMatch(old, it) {
                it = it.revised(after: old)
                nextDiffWriteIndex = idx
                items[idx] = it
            }
            if let saved = oldLayouts[it.id], saved.kind == it.kind {
                layoutEngine.insert(
                    at: idx,
                    id: it.id,
                    height: saved.entry.height,
                    spacingAfter: it.spacingAfter,
                    measured: saved.entry.isMeasured,
                    minHeight: saved.entry.minHeight)
            } else {
                layoutEngine.insert(
                    at: idx,
                    id: it.id,
                    height: heightEstimator.height(for: it),
                    spacingAfter: it.spacingAfter,
                    measured: false)
            }
        }
    }

    /// Compensate scroll origin when scrolled up and rows above the viewport changed height,
    /// or when pinned to the bottom and the replaced slice sits wholly above the viewport.
    private func compensateScroll(
        for change: TranscriptChange, anchor: TranscriptAnchor?, pinnedTailTop: CGFloat?
    ) {
        if let anchor,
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
        } else if let pinnedTailTop, layoutEngine.entries.indices.contains(change.newRows.upperBound) {
            let offscreenShift = layoutEngine.entries[change.newRows.upperBound].yOffset - pinnedTailTop
            if abs(offscreenShift) > 0.5 {
                applyDocumentHeight(
                    layoutEngine.totalHeight,
                    scrollOriginDelta: 0,
                    pinIfNeeded: true,
                    allowSmoothGlide: !following.isSettling,
                    pinnedShiftAbove: offscreenShift)
            }
        }
    }

    private func trackChangedRows(_ rows: Range<Int>, revealNewIDs: Set<String>) {
        for idx in rows {
            let it = items[idx]
            if case .tool(let call, _) = it.payload, call.isRunning && call.startedAt != nil {
                runningToolIDs.insert(it.id)
            } else {
                runningToolIDs.remove(it.id)
            }
            if revealNewIDs.contains(it.id) {
                startRevealIfNeeded(for: it, estimatedHeight: heightEstimator.height(for: it))
            }
        }
    }

    // MARK: Animating a projection's change

    /// Where things were drawn before a change, for motion to start from.
    private struct MotionStart {
        /// Each mounted row's frame plus any in-flight shift; empty when rows should not slide.
        var rowFrames: [String: CGRect] = [:]
        let guides: NestingGuideLayer.Drawn
        let clipOriginY: CGFloat
        let totalHeight: CGFloat
    }

    /// Capture where mounted rows are drawn now so surviving rows can glide smoothly when
    /// heights shift; nil when nothing may move (no window, or Reduce Motion).
    private func captureMotionStart(rowFrames: Bool) -> MotionStart? {
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        var start = MotionStart(
            guides: nestingGuideLayer.drawn,
            clipOriginY: enclosingScrollView?.contentView.bounds.origin.y ?? 0,
            totalHeight: layoutEngine.totalHeight)
        if rowFrames {
            start.rowFrames.reserveCapacity(mountedViews.count)
            for (id, view) in mountedViews {
                start.rowFrames[id] = view.frame.offsetBy(dx: 0, dy: Self.inFlightShift(of: view))
            }
        }
        return start
    }

    /// CoreAnimation polish (GPU-only, never mutates layout). Motion is measured on screen:
    /// pinned to the bottom, a fold also moves the scroll origin, so document-space deltas
    /// would slide rows that never moved and snap the ones that did.
    private func animateChange(
        _ change: TranscriptChange,
        from start: MotionStart,
        foldSnapshot: FoldSnapshot?,
        expandedGroupID: String?,
        _ motion: Motion.Glide
    ) {
        let originShift = (enclosingScrollView?.contentView.bounds.origin.y ?? 0) - start.clipOriginY
        let maxShift = max(400, enclosingScrollView?.contentView.bounds.height ?? 400)
        let tailShift = start.totalHeight - layoutEngine.totalHeight
        if let snap = foldSnapshot,
           let targetGroupID = snap.targetGroupID ?? snap.rawItemID.flatMap({ groupIDByRawItemID[$0] }),
           let groupView = mountedViews[targetGroupID],
           snap.rawItemID.map({ itemIndexByID[$0] == nil }) ?? true
        {
            // Anchor the clip strictly below the post-collapse group card (shifted by any
            // in-flight/origin offset) so windowed groups that grow on collapse never show
            // collapsing child snapshots bleeding behind their translucent rows.
            let groupStartTop = start.rowFrames[targetGroupID].map { $0.minY + originShift } ?? groupView.frame.minY
            let clipStartTop = groupStartTop + groupView.frame.height
            animateFoldSnapshot(
                snap,
                clipStartTop: clipStartTop,
                groupEndBottom: groupView.frame.maxY,
                originShift: originShift,
                tailShift: tailShift,
                maxShift: maxShift,
                motion)
        }
        if !start.rowFrames.isEmpty {
            animateVerticalShifts(
                from: start.rowFrames,
                originShift: originShift,
                unchangedAbove: change.prefix,
                unchangedFrom: change.newRows.upperBound,
                tailShift: tailShift,
                maxShift: maxShift,
                motion)
        }
        nestingGuideLayer.glide(
            from: start.guides, shift: start.rowFrames.isEmpty ? nil : originShift, limit: maxShift, motion)
        if let expandedGroupID {
            animateExpandedGroupChildren(settledRows(inExpandedGroup: expandedGroupID))
        }
    }

    /// The first settled rows listed under an expanded group.
    private func settledRows(inExpandedGroup groupID: String) -> [String] {
        guard let groupIdx = itemIndexByID[groupID],
              case .toolGroup(let payload) = items[groupIdx].payload,
              payload.isExpanded
        else { return [] }
        let parentDepth = items[groupIdx].depth
        var childIDs: [String] = []
        var scan = groupIdx + 1
        while scan < items.count && items[scan].depth > parentDepth && childIDs.count < 12 {
            if !ToolGrouper.isActive(items[scan]) {
                childIDs.append(items[scan].id)
            }
            scan += 1
        }
        return childIDs
    }

    /// Keep each one-line ticker (a sub-agent row's, a nested group's window) on what it
    /// shows until that has been up for `minimumTickerSeconds`, then let it jump to
    /// whatever is current. A sub-agent can make a dozen calls a second, and a line
    /// rewritten that fast cannot be read; counts and state on the row stay current.
    /// Returns the first row overridden by dwell, if any.
    private func holdTickers(in projected: inout [TranscriptItem]) -> Int? {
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
    private static func row(_ row: TranscriptItem, holdingTicker shown: String) -> TranscriptItem? {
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

    func clearActiveFoldGhostLayers() {
        for ghost in activeFoldGhostLayers {
            ghost.sublayers?.forEach { $0.removeAllAnimations() }
            ghost.removeAllAnimations()
            ghost.removeFromSuperlayer()
        }
        activeFoldGhostLayers.removeAll(keepingCapacity: false)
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
        maxShift: CGFloat,
        _ motion: Motion.Glide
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

        let (duration, timing) = (motion.duration, motion.timing)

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
        fade.duration = motion.fadeDuration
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
        maxShift: CGFloat,
        _ motion: Motion.Glide
    ) {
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
            view.layer?.glideRow(from: dy, limit: maxShift, motion)
            if let known = previousRowFrames[id] {
                view.layer?.stepRow(from: known.minX - view.frame.minX, motion)
            }
        }
    }

    /// Put `item` where the row `oldID` is, in one step: the row changes identity (an edit
    /// preview becoming its call's row) without an instant where it is gone.
    func replaceItem(id oldID: String, with item: TranscriptItem) {
        flushPendingProjection()
        folding.renameDiff(oldID, to: item.id)
        guard oldID != item.id, let rawIdx = rawItemIndexByID[oldID], rawItemIndexByID[item.id] == nil else {
            upsertItem(item, reveal: false)
            return
        }
        // A row still waiting to come in, or on its way, goes on doing so under its new name.
        let arrival = mountedViews[oldID]?.layer?.animation(forKey: CALayer.rowArrivalKey)
        if !isReloadingHistory { reveals.rename(oldID, to: item.id) }
        defer {
            if let arrival { mountedViews[item.id]?.layer?.add(arrival, forKey: CALayer.rowArrivalKey) }
        }
        guard groupTools || demoteNotes || editFold != nil else {
            let shownSince = cardHolds.runningSince(oldID)
            removeItem(id: oldID)
            upsertItem(item, insertAt: rawIdx, reveal: false)
            if ToolGrouper.isActive(item), let shownSince {
                cardHolds.resumeRunning(item.id, since: shownSince)
            }
            return
        }
        noteRawItemsMutation(from: rawIdx)
        rawItems[rawIdx] = item
        rawItemIndexByID.removeValue(forKey: oldID)
        rawItemIndexByID[item.id] = rawIdx
        if isReloadingHistory { return }
        // The row has been showing all along: its running look counts from the old row's start.
        let shownSince = cardHolds.runningSince(oldID)
        cardHolds.forget(oldID)
        if ToolGrouper.isActive(item) {
            cardHolds.resumeRunning(item.id, since: shownSince ?? CACurrentMediaTime())
        }
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
    }

    /// Take away a prompt's stand-in for the host's echo of it, which is upserted next and goes
    /// on arriving from where the stand-in was.
    func removeStandIn(id: String) {
        promptArrivals.handOver(id)
        removeItem(id: id)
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
        cardHolds.forget(id)
        if projectionBatchDepth > 0 {
            projectionPending = true
            return
        }
        if groupTools || demoteNotes || editFold != nil {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
            return
        }
        guard let idx = itemIndexByID[id] else { return }
        find.contentWillChange()
        reveals.forget(id)
        removeAttributedCache(for: id)
        accessibilityRowProxies.removeValue(forKey: id)
        if let oldView = mountedViews.removeValue(forKey: id) {
            recycle(oldView)
        }
        appliedStates.removeValue(forKey: id)
        // The row may be about to come back (`replaceItem`), so removing one the selection
        // starts or ends in only clamps it.
        let selectionEndpoints = textSelection.endpoints(in: items).flatMap {
            $0.anchorID == id || $0.focusID == id ? nil : $0
        }
        items.remove(at: idx)
        rebuildItemIndexMap()
        layoutEngine.remove(at: idx)
        syncStackedToolSpacing(around: idx)
        find.contentDidChange()
        restoreSelection(selectionEndpoints)
        runningToolIDs.remove(id)
        mountViews(in: pcodeClipViewportRect)
        syncLiveRunningTimer()
        places.forgetShownTurn()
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
        let item = liveTurn.begin(
            prompt: prompt, isSide: isSide, turnID: turnID, isMainTurn: isMainTurn, label: label,
            promptSource: promptSource.isEmpty ? (fromSide ? "side" : "") : promptSource,
            startedAt: turnStartTime(reveal: reveal))
        if isMainTurn && !isSide {
            endEditFoldForLiveTurn(evenIfSent: true)
            resumeLivePeekIfHeld()
        }
        if following.turnStarted(byReader: forcePin, isPaneActive: isPaneActive) { refreshJumpToBottomVisibility() }
        upsertItem(item, reveal: reveal)
    }

    /// Continue the previous turn in place without duplicating the user's prompt bubble:
    /// appends a lightweight continuation divider carrying the continuation's `turnID`.
    func beginContinuationTurn(
        kind: ContinuationKind,
        turnID: String? = nil,
        forcePin: Bool = true,
        reveal: Bool = true
    ) {
        flushPendingProjection()
        finishStreamingMessage(reveal: reveal)
        let item = liveTurn.beginContinuation(
            kind: kind, turnID: turnID, startedAt: turnStartTime(reveal: reveal))
        resumeLivePeekIfHeld()
        if following.turnStarted(byReader: forcePin, isPaneActive: isPaneActive) { refreshJumpToBottomVisibility() }
        upsertItem(item, reveal: reveal)
    }

    /// `LiveTurn.timeMainTurn`.
    func timeMainTurnFromNow() { liveTurn.timeMainTurn(from: CACurrentMediaTime()) }

    /// When a turn starting now began, for timing it. A turn read back was timed by its journal.
    private func turnStartTime(reveal: Bool) -> TimeInterval? {
        reveal && !isReloadingHistory ? CACurrentMediaTime() : nil
    }

    /// Append a complete assistant Markdown message in a single parse pass (used for settled
    /// history replay and non-delta `Message` events instead of streaming settle + reconcile).
    func appendCompleteMessage(id: String, markdown: String, reveal: Bool = true) {
        flushPendingProjection()
        finishStreamingMessage(reveal: reveal)
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let blocks = TranscriptMarkdown.parseBlocks(markdown)
        let rows = MessageRows.rows(from: blocks, messageID: id, copyMarkdown: markdown)
        guard let last = rows.last else { return }
        let answer = LiveTurn.Answer(messageID: id, lastRowID: last.id, markdown: markdown)
        if isReloadingHistory {
            for row in rows { appendRawItem(row) }
            liveTurn.messageFinished(answer)
            return
        }
        if reveal { liveTurn.outputArrived() }
        settleRowsAbove(messageID: id)
        find.contentWillChange()
        for row in rows { appendStreamedItem(row, reveal: reveal, isOpen: false) }
        liveTurn.messageFinished(answer)
        finishStreamedItemsUpdate()
    }

    /// Begin streaming a new assistant Markdown message at the tail of the transcript.
    func beginStreamingMessage(id: String) {
        flushPendingProjection()
        finishStreamingMessage()
        liveTurn.beginMessage(id: id)
    }

    /// Append a token delta to the active streaming message. Settled top-level blocks are
    /// committed to the layout and reveal queue, and the stable start of the open one is
    /// drafted below them (zero raw `**bold` snapping either way).
    func appendStreamingDelta(_ delta: String, reveal: Bool = true) {
        flushPendingProjection()
        guard !delta.isEmpty else { return }
        let message = liveTurn.currentMessage()
        let settled = message.append(delta)
        if !settled.isEmpty {
            commitSettledBlocks(settled, of: message, reveal: reveal)
        }
        if reveal {
            updateStreamingDraft(of: message)
            // Code shows whole lines: text that hasn't finished one is no reason to wait.
            if !message.isDraftingCode { scheduleTextPause() }
        }
    }

    private func scheduleTextPause() {
        textPauseTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in self?.textPaused() }
        textPauseTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + LiveTurn.textPause, execute: timer)
    }

    /// No text has come for a moment. A model that goes on to call a tool says its text is over
    /// only once the call starts, which can be seconds later: rather than leave the last word
    /// out and the ones before it half faded until then, show it all. More text types on from there.
    func textPaused() {
        guard reveals.paceMode != .off, isPaneActive, !isReloadingHistory, let message = liveTurn.message
        else { return }
        flushPendingProjection()
        if let row = message.pausedDraft() { growDraft(to: row) }
        guard let rowID = message.draftRowID else { return }
        reveals.textPaused(rowID)
        if reveals.isActive { ensureDisplayLinkRunning() }
    }

    private func growDraft(to row: TranscriptItem) {
        textArrived()
        refreshLiveHeading()
        find.contentWillChange()
        resumeDraftRevealIfNeeded(for: row)
        updateStreamedItem(row)
        reveals.textPaused(row.id, false)
        ensureDisplayLinkRunning()
        finishStreamedItemsUpdate()
    }

    /// Show what is certain of the block still being written.
    private func updateStreamingDraft(of message: LiveMessage) {
        guard reveals.paceMode != .off, isPaneActive, !isReloadingHistory else { return }
        switch message.updateDraft(
            minimumInterval: liveTurn.minimumDraftInterval, includesProse: reveals.paceMode == .typed)
        {
        case .unchanged:
            return
        case .waiting(let timer):
            DispatchQueue.main.asyncAfter(deadline: .now() + timer.delay) { [weak self] in
                guard let self, let message = self.liveTurn.message, message.draftDue(timer) else { return }
                self.flushPendingProjection()
                self.updateStreamingDraft(of: message)
            }
            return
        case .newRow(let row):
            // As in `commitSettledBlocks`: rows above settle before prose lands below them.
            settleRowsAbove(messageID: message.id)
            find.contentWillChange()
            appendStreamedItem(row, reveal: true, isOpen: true)
            finishStreamedItemsUpdate()
        case .grown(let row):
            growDraft(to: row)
        case .code(let changed, let new):
            growCodeDraft(changed: changed, new: new, messageID: message.id)
        }
    }

    private func growCodeDraft(changed: [TranscriptItem], new: [TranscriptItem], messageID: String) {
        if new.isEmpty {
            textArrived()
            refreshLiveHeading()
        } else {
            settleRowsAbove(messageID: messageID)
        }
        find.contentWillChange()
        for row in changed {
            if new.isEmpty { resumeDraftRevealIfNeeded(for: row) }
            updateStreamedItem(row)
            // A chunk with another below it is full, and the next one waits for its reveal.
            if new.isEmpty { reveals.textPaused(row.id, false) } else { reveals.textFinished(row.id) }
        }
        for row in new {
            draftedCodeIDs.insert(row.id)
            appendStreamedItem(row, reveal: true, isOpen: row.id == new.last?.id)
        }
        scheduleTextPause()
        if reveals.isActive { ensureDisplayLinkRunning() }
        finishStreamedItemsUpdate()
    }

    /// Leaving the pane finishes a drafted row's reveal. Pick it up past the text already
    /// shown, so what comes next types out without fading anything on screen again.
    private func resumeDraftRevealIfNeeded(for item: TranscriptItem) {
        guard reveals.state(of: item.id) == nil, isRevealRowInView(item.id),
              let row = mountedViews[item.id]
        else { return }
        if item.kind == .codeBlock {
            let height = row.frame.height
            startRevealIfNeeded(for: item, estimatedHeight: height, isOpen: true, alreadyShown: height)
        } else if let shown = row.primaryTextView?.totalInkSweepLength {
            startRevealIfNeeded(for: item, estimatedHeight: 0, isOpen: true, alreadyShown: shown)
        }
    }

    /// Finalize the active streaming message: settle any remaining tail block into the reveal
    /// queue (never abruptly snapping/flushing active reveals), reconcile emitted blocks against
    /// the authoritative final parse, and attach Copy Markdown.
    func finishStreamingMessage(reveal: Bool = true) {
        // Every top-level tool start tries to finish prose. Without a stream this is a
        // no-op: flushing here would re-group the entire transcript per catch-up call.
        guard let message = liveTurn.message else { return }
        flushPendingProjection()
        let remaining = message.finish()
        if !remaining.isEmpty {
            commitSettledBlocks(remaining, of: message, reveal: reveal)
        }
        let finished = message.finalRows()
        if let finished { reconcileRows(with: finished) }
        liveTurn.messageFinished(finished?.answer)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Bring a finished message's rows (prose, tables, code) in line with the authoritative
    /// final parse, so it can never stay diverged if incremental settling ever differed from
    /// the complete document (e.g. trailing reference definitions).
    private func reconcileRows(with finished: LiveMessage.Final) {
        var mutatedContent = false
        func markContentMutation() {
            if !mutatedContent {
                find.contentWillChange()
                mutatedContent = true
            }
        }
        func applyUpdate(rawIdx: Int?, displayIdx: Int?, expected: TranscriptItem, useExpectedSpacing: Bool) {
            func updated(_ current: TranscriptItem) -> TranscriptItem {
                MessageRows.reconciled(
                    current, to: expected,
                    spacingAfter: useExpectedSpacing ? expected.spacingAfter : current.spacingAfter)
            }
            if let rawIdx {
                noteRawItemsMutation(from: rawIdx)
                rawItems[rawIdx] = updated(rawItems[rawIdx])
            }
            if let displayIdx { items[displayIdx] = updated(items[displayIdx]) }
        }

        var touchedDemotedRow = false
        for expected in finished.rows {
            let itemID = expected.id
            let rawIdx = rawItemIndexByID[itemID]
            let idx = itemIndexByID[itemID]
            guard let existing = idx.map({ items[$0] }) ?? rawIdx.map({ rawItems[$0] }) else { continue }

            switch MessageRows.difference(from: existing, to: expected) {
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

        if !finished.extraRowIDs.isEmpty {
            markContentMutation()
            let selectionEndpoints = textSelection.endpoints(in: items)
            for itemID in finished.extraRowIDs {
                if narrationIDByRawItemID[itemID] != nil { touchedDemotedRow = true }
                reveals.forget(itemID)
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
            rebuildRawItemIndexMap()
            rebuildItemIndexMap()
            // Before anything projects again, which would look the selection up by its old indexes.
            restoreSelection(selectionEndpoints)
        }
        if touchedDemotedRow {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
        }
        if mutatedContent {
            find.contentDidChange()
            textSelection.clamp(rowCount: items.count, textLength: copyTextLength(at:))
        }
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

    /// Bring every row above to its final height before text of `messageID` lands below.
    private func settleRowsAbove(messageID: String) {
        textArrived()
        restAwakeThought()
        flushDeferredSettles()
        flushHeldOpenToolFolds()
        closeWorkSection(beforeMessage: messageID)
        refreshLiveHeading()
    }

    private func commitSettledBlocks(_ blocks: [MarkdownBlock], of message: LiveMessage, reveal: Bool) {
        // Rows above settle into their final height before prose lands below them: a row
        // still held in its running look or a held-open fold
        // would otherwise shrink under the answer moments later and pull it upward.
        settleRowsAbove(messageID: message.id)
        let settled = message.settle(blocks)
        find.contentWillChange()
        if let gap = settled.gapAbove { raiseSpacingAfter(ofItemID: gap.rowID, to: gap.spacing) }
        for row in settled.draftedRows { settleDraft(as: row, reveal: reveal) }
        let draftedGroup = settled.draftedRows.last?.codeBlockGroupID
        for (offset, row) in settled.newRows.enumerated() {
            // The rest of a code card already on screen lines up with it.
            if let draftedGroup, row.codeBlockGroupID == draftedGroup { draftedCodeIDs.insert(row.id) }
            appendStreamedItem(row, reveal: reveal && offset >= settled.shownCount, isOpen: false)
        }
        finishStreamedItemsUpdate()
    }

    private func appendRawItem(_ item: TranscriptItem) {
        let rawIdx = rawItems.count
        noteRawItemsMutation(from: rawIdx)
        rawItems.append(item)
        rawItemIndexByID[item.id] = rawIdx
    }

    private func appendStreamedItem(_ item: TranscriptItem, reveal: Bool, isOpen: Bool) {
        appendRawItem(item)
        let estHeight = heightEstimator.height(for: item)
        let idx = items.count
        items.append(item)
        itemIndexByID[item.id] = idx
        layoutEngine.append(id: item.id, height: estHeight, spacingAfter: item.spacingAfter, measured: false)
        if reveal {
            startRevealIfNeeded(for: item, estimatedHeight: estHeight, isOpen: isOpen)
        }
    }

    /// Give the drafted row its finished block. Its text only grew, unless the block turned
    /// out to be something else (a table, say), which then reveals as what it is.
    private func settleDraft(as item: TranscriptItem, reveal: Bool) {
        let kindChanged = itemIndexByID[item.id].map { items[$0].kind != item.kind } ?? false
        updateStreamedItem(item)
        if kindChanged {
            reveals.forget(item.id)
            if reveal { startRevealIfNeeded(for: item, estimatedHeight: heightEstimator.height(for: item)) }
        } else {
            reveals.textFinished(item.id)
        }
        if reveals.isActive { ensureDisplayLinkRunning() }
    }

    /// Replace a streamed row's content in place.
    private func updateStreamedItem(_ item: TranscriptItem) {
        func updated(_ current: TranscriptItem) -> TranscriptItem {
            MessageRows.replacing(current, payload: item.payload, spacingAfter: item.spacingAfter)
        }
        removeAttributedCache(for: item.id)
        if let rawIdx = rawItemIndexByID[item.id] {
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = updated(rawItems[rawIdx])
        }
        if let idx = itemIndexByID[item.id] {
            items[idx] = updated(items[idx])
            // A mounted row keeps its height until `mountViews` measures it again.
            layoutEngine.replaceEntry(
                at: idx,
                id: item.id,
                height: mountedViews[item.id] == nil ? heightEstimator.height(for: item) : nil,
                spacingAfter: item.spacingAfter)
        }
    }

    private func finishStreamedItemsUpdate() {
        find.contentDidChange()
        if following.mode == .userScrolledUp {
            noteUnread()
        }
        mountViews(in: pcodeClipViewportRect)
        markUnreadIfOverflowedWhilePaused()
    }

    private func applyRevealLook(to textView: TextKit2BlockView?) {
        guard let textView else { return }
        let look = reveals.look
        if textView.revealEffect != look.effect { textView.revealEffect = look.effect }
        if textView.revealEffectParams != look.params { textView.revealEffectParams = look.params }
    }

    /// Reveal a row that just arrived, if the reader is there to see it.
    private func startRevealIfNeeded(
        for item: TranscriptItem, estimatedHeight: CGFloat, isOpen: Bool = false, alreadyShown: CGFloat? = nil
    ) {
        guard window != nil,
              isPaneActive,
              following.mode != .pausedAway,
              following.mode != .resumingDwell
        else { return }
        // With no turn streaming, a row the reader is not following and cannot see would only
        // reveal later, when they scroll to it.
        guard followsLiveOutput || following.mode == .pinnedToBottom || isRevealRowInView(item.id)
        else { return }
        // A prompt is one finished thing its reader already knows: wiping it in line by line
        // looked painted on, and waiting behind the rows still typing out looked like lag.
        if item.kind == .prompt {
            if reveals.paceMode != .off { promptArrivals.begin(item.id, at: CACurrentMediaTime()) }
            return
        }
        if reveals.start(item, estimatedHeight: estimatedHeight, isOpen: isOpen, alreadyShown: alreadyShown) {
            ensureDisplayLinkRunning()
        }
    }

    /// Append a tool card to the live stream (settling any preceding open assistant message).
    func appendStreamingToolCall(_ call: PeekToolCall) {
        finishStreamingMessage()
        liveTurn.outputArrived()
        let item = liveTurn.toolRow(for: call, rowCount: rawItems.count)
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
    func upsertNote(_ item: TranscriptItem, reveal: Bool) {
        flushPendingProjection()
        let isNew = (isReloadingHistory ? rawItemIndexByID : itemIndexByID)[item.id] == nil
        let lastRow = (isReloadingHistory ? rawItems : items).last { !LiveHeading.isOwnRow($0) }
        guard isNew, let lastRow, let joined = liveTurn.joinFailedTurn(item, below: lastRow.id) else {
            upsertItem(item, reveal: reveal)
            return
        }
        if isReloadingHistory {
            setLastRawSpacing(joined.tailSpacing)
        } else {
            setSpacingAfter(joined.tailSpacing, ofItemID: lastRow.id)
        }
        upsertItem(joined.note, reveal: reveal)
    }

    private func setLastRawSpacing(_ spacing: CGFloat) {
        guard let index = rawItems.indices.last else { return }
        noteRawItemsMutation(from: index)
        rawItems[index] = rawItems[index].withSpacingAfter(spacing)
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
        status: PeekTurn.Status,
        reveal: Bool = true,
        suppressStatusBadge: Bool = false
    ) {
        flushPendingProjection()
        restAwakeThought()
        flushDeferredSettles()
        flushHeldOpenToolFolds()
        finishStreamingMessage(reveal: reveal)
        // The closing rows go on the answer or the error, so the heading steps out from under it.
        textArrived()
        refreshLiveHeading()
        // The turn's closing rows still arrive as part of it.
        defer {
            let closed = liveTurn.close()
            if !closed.wasSide {
                if let startedAt = closed.startedAt { noteTurnElapsed(CACurrentMediaTime() - startedAt) }
                foldFinishedTurns()
                positionAnswerRule()
            }
            if !followsLiveOutput { completeUnseenRevealsUnlessFollowing() }
        }
        let ending = liveTurn.ending(
            status: status, suppressStatusBadge: suppressStatusBadge,
            lastRow: isReloadingHistory ? rawItems.last : items.last, rowCount: rawItems.count)
        switch ending {
        case .nothing:
            return
        case .badge(let row):
            upsertItem(row, reveal: reveal)
        case _ where isReloadingHistory:
            endReloadedTurn(ending)
        case .gapBelowError:
            if let last = items.last { setSpacingAfter(LiveTurn.endSpacing, ofItemID: last.id) }
        case .copyButton(let payload):
            let lastIdx = items.count - 1
            func withCopyButton(_ row: TranscriptItem) -> TranscriptItem {
                MessageRows.replacing(row, payload: payload, spacingAfter: LiveTurn.answerSpacing)
            }
            if let rawIdx = rawItemIndexByID[items[lastIdx].id] {
                noteRawItemsMutation(from: rawIdx)
                rawItems[rawIdx] = withCopyButton(rawItems[rawIdx])
            }
            items[lastIdx] = withCopyButton(items[lastIdx])
            layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: LiveTurn.answerSpacing)
            mountViews(in: pcodeClipViewportRect)
        case .copyRow(let row):
            let lastIdx = items.count - 1
            if let rawIdx = rawItemIndexByID[items[lastIdx].id] {
                noteRawItemsMutation(from: rawIdx)
                rawItems[rawIdx] = rawItems[rawIdx].withSpacingAfter(4)
            }
            items[lastIdx] = items[lastIdx].withSpacingAfter(4)
            layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: 4)
            find.contentWillChange()
            appendStreamedItem(row, reveal: reveal, isOpen: false)
            finishStreamedItemsUpdate()
        case .gap:
            let lastIdx = items.count - 1
            setLastRawSpacing(LiveTurn.answerSpacing)
            items[lastIdx] = items[lastIdx].withSpacingAfter(LiveTurn.answerSpacing)
            layoutEngine.updateSpacingAfter(at: lastIdx, spacingAfter: LiveTurn.answerSpacing)
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// `ending` while history replays, when only `rawItems` is current.
    private func endReloadedTurn(_ ending: LiveTurn.Ending) {
        guard let lastIdx = rawItems.indices.last else { return }
        switch ending {
        case .nothing, .badge:
            break
        case .gapBelowError:
            setLastRawSpacing(LiveTurn.endSpacing)
        case .copyButton(let payload):
            noteRawItemsMutation(from: lastIdx)
            rawItems[lastIdx] = MessageRows.replacing(
                rawItems[lastIdx], payload: payload, spacingAfter: LiveTurn.answerSpacing)
        case .copyRow(let row):
            setLastRawSpacing(4)
            appendRawItem(row)
        case .gap:
            setLastRawSpacing(LiveTurn.answerSpacing)
        }
    }

    /// Re-pin to bottom and scroll immediately. `byReader` (the floating "Jump to bottom"
    /// control) resumes following even in a paused pane, so the control doesn't come straight back
    /// with the next row that grows below the fold; programmatic calls leave it `.pausedAway`.
    func scrollToBottomAndPin(byReader: Bool = false) {
        stopGliding()
        // Jumping after the turn ended must not wake reveals that were waiting below the fold.
        if !followsLiveOutput { completeUnseenReveals() }
        following.jumpToBottom(isPaneActive: byReader || isPaneActive, passing: latestAnswerID)
        refreshJumpToBottomVisibility()
        places.dropAnswerLanding()
        settleAtTrueBottom()
        if let clipHeight = enclosingScrollView?.contentView.bounds.height, clipHeight > 0 {
            lastReconciledClipHeight = clipHeight
        }
        if reveals.isActive {
            ensureDisplayLinkRunning()
        }
        updateVisibleTurnIfNeeded()
    }

    // MARK: - Answer Hold

    private var latestAnswerID: String? { Narration.latestAnswerStart(in: items)?.messageID }

    /// Scroll origin to read the answer at `index` from: its first row just below the top of
    /// the viewport, with room for the turn's "Worked for" row between them if it has work.
    private func answerTopOriginY(index: Int, in scrollView: NSScrollView) -> CGFloat {
        layoutEngine.entries[index].yOffset - workRoom(aboveAnswerAt: index)
            - scrollView.contentInsets.top - ScrollFollowing.answerTopMargin
    }

    private func workRoom(aboveAnswerAt index: Int) -> CGFloat {
        foldsFinishedWork && Narration.followsWork(index, in: items) ? TurnWork.room : 0
    }

    /// `FoldContext.heldAnswerTop`.
    private func heldAnswerTopLeavingRoomForWork() -> CGFloat? {
        guard let held = following.heldAnswerID, let scrollView = enclosingScrollView,
              let index = items.firstIndex(where: { Narration.messageID(for: $0) == held }),
              layoutEngine.entries.indices.contains(index),
              // Its top may be off already, under the plan drawer.
              answerTopOriginY(index: index, in: scrollView) <= scrollView.contentView.bounds.minY + 0.5
        else { return nil }
        return layoutEngine.entries[index].yOffset
    }

    /// The answer following may have to stop at. A Peek follows past it.
    private func latestAnswer(in scrollView: NSScrollView) -> ScrollFollowing.Answer? {
        // Without a height yet, every answer would seem to have reached the top.
        guard (scrollView as? TranscriptScrollView)?.pausePolicy != .peek,
              unobstructedViewportHeight(in: scrollView) > 0,
              let answer = Narration.latestAnswerStart(in: items),
              layoutEngine.entries.indices.contains(answer.index)
        else { return nil }
        var originY = answerTopOriginY(index: answer.index, in: scrollView)
        // The plan drawer was opened over this answer, so it is already past the drawer's edge:
        // stop once it reaches the pane's own top, rather than never.
        if scrollView.contentView.bounds.origin.y > originY + 0.5 { originY += scrollView.contentInsets.top }
        return .init(messageID: answer.messageID, originY: originY)
    }

    /// The view has reached an answer's top: stop following there.
    private func holdAtAnswer(_ messageID: String) {
        following.hold(at: messageID)
        reportGlide()
        refreshJumpToBottomVisibility()
        if !followsLiveOutput { completeUnseenReveals() }
    }

    private func resumeFollowingIfHeldAnswerBecameNarration() {
        guard let scrollView = enclosingScrollView,
              following.resumeFromHeldAnswer(
                  isPaneActive: isPaneActive,
                  // A message sent to the user is never narration, whatever follows it.
                  stillAnswers: {
                      Narration.isToUser(messageID: $0) || Narration.latestAnswerStart(in: items) != nil
                  })
        else { return }
        guard following.mode == .pinnedToBottom else {
            // A background pane stays paused; returning to it dwells, then glides down.
            markUnreadIfOverflowedWhilePaused()
            return
        }
        refreshJumpToBottomVisibility()
        catchUpToBottom(in: scrollView)
    }

    /// Go to the bottom of a view that follows again: gently while output is arriving, else at
    /// once, since there is nothing left to follow.
    private func catchUpToBottom(in scrollView: NSScrollView) {
        // Trim any stale blank slack below the real content before measuring the catch-up distance
        // so the resume glide lands on the last line rather than scrolling into empty space.
        trimUnreachedBottomSlack(in: scrollView)
        let dist = distanceFromBottom(in: scrollView)
        guard dist > 0.5 else { return }
        if window != nil, followsLiveOutput {
            following.glideGently(over: dist)
            ensureDisplayLinkRunning()
            reportGlide()
        } else {
            settleAtTrueBottom()
        }
    }

    /// Put a pinned view at the content's true bottom, without a glide.
    func settleAtTrueBottom() {
        settlingAtTrueBottom {
            applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// An external prompt can arrive while an idle Peek is showing the previous answer.
    private func resumeLivePeekIfHeld() {
        guard following.isHoldingAnswer || places.isAnswerLandingPending,
              (enclosingScrollView as? TranscriptScrollView)?.pausePolicy == .peek else { return }
        openPeek(running: true)
    }

    /// A running Peek is a live tail, not a request to read the answer from the start.
    /// An automatic answer hold can resume, but a reader's own scroll or selection wins.
    func openPeek(running: Bool) {
        guard running else { return revealLatestAnswer() }
        guard following.mode != .userScrolledUp || following.isHoldingAnswer,
              !following.isLiveScrolling, !textSelection.isDragging, !textSelection.hasSelectedText else { return }
        scrollToBottomAndPin()
    }

    /// The rows were just drawn from scratch: start reading at the latest answer's first line,
    /// or at the bottom when all of it fits.
    func landOnLatestAnswer() {
        // Stopped at an answer while drawing, before the view had its place.
        if following.isHoldingAnswer { scrollToBottomAndPin() }
        revealLatestAnswer()
    }

    /// The latest answer, when the view follows the bottom beyond where that answer is read
    /// from: the reader chose to be past it.
    var answerPassedAtBottom: String? {
        guard following.followsBottom, let scrollView = enclosingScrollView,
              let answer = Narration.latestAnswerStart(in: items),
              layoutEngine.entries.indices.contains(answer.index),
              scrollView.contentView.bounds.minY > answerTopOriginY(index: answer.index, in: scrollView) + 0.5
        else { return nil }
        return answer.messageID
    }

    /// Back to the bottom if `messageID`, which the reader had passed, is still the latest answer.
    func returnToBottom(passing messageID: String) {
        if latestAnswerID == messageID { scrollToBottomAndPin() }
    }

    /// The view grew (a card fitted to its content) until everything shows: nothing is left to
    /// stop for, so follow again. The answer can still hold once it outgrows the view.
    func followAgainIfHeldAnswerFits() {
        guard following.isHoldingAnswer, let scrollView = enclosingScrollView,
              layoutEngine.totalHeight <= unobstructedViewportHeight(in: scrollView) + 0.5 else { return }
        scrollToBottomAndPin()
        following.holdAgain()
    }

    /// Bring the latest answer into view for someone glancing at the transcript (Peek): its
    /// first line at the top, under the "Worked for" row if there is one, so as much of it shows as fits, or simply the bottom when the
    /// whole answer already fits. Waits for the viewport to have a size if it has none yet.
    ///
    /// Runs on the scroll view's next layout, so a view just moved into a differently sized
    /// card (a live pane's transcript shown in Peek) measures against its new size. A view the
    /// reader has scrolled away from the bottom is theirs and stays where it is.
    func revealLatestAnswer() {
        guard following.mode == .pinnedToBottom || following.mode == .pausedAway else { return }
        places.awaitAnswer()
        enclosingScrollView?.needsLayout = true
    }

    /// Run a `revealLatestAnswer` that was waiting for layout; a no-op otherwise.
    func resolvePendingAnswerReveal() {
        if let clipHeight = enclosingScrollView?.contentView.bounds.height, clipHeight > 0 {
            lastReconciledClipHeight = clipHeight
        }
        scrollToUnreadContentIfReady()
        scrollToPendingMatch()
        guard places.isAnswerLandingPending, let scrollView = enclosingScrollView else { return }
        let viewport = unobstructedViewportHeight(in: scrollView)
        guard viewport > 0, bounds.width > 1 else { return }
        places.dropAnswerLanding()
        guard following.mode == .pinnedToBottom || following.mode == .pausedAway else { return }
        guard let answer = Narration.leadingAnswerStart(in: items),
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
        if answerToEnd + workRoom(aboveAnswerAt: answer.index) + ScrollFollowing.answerTopMargin <= viewport {
            // The whole answer fits: the bottom shows all of it and whatever led up to it.
            // Its top stays on screen there, so it can still hold if it keeps streaming.
            scrollToBottomAndPin()
            following.holdAgain()
            return
        }
        following.rest(at: answer.messageID, passing: latestAnswerID ?? answer.messageID)
        refreshJumpToBottomVisibility()
        updateVisibleTurnIfNeeded()
    }

    // MARK: - Unread boundary

    /// How many of the conversation's own prompts the transcript holds (side questions
    /// and prompts still waiting to be sent aside), for remembering what was seen.
    var mainPromptCount: Int {
        rawItems.reduce(0) { $0 + (TranscriptPlaces.isMainPrompt($1) ? 1 : 0) }
    }

    /// Note that what is past `position` is new (nil: nothing is), and with `scroll` bring
    /// its first row near the top when what is new does not fit on screen.
    /// History loads asynchronously, so the boundary resolves again each time one lands
    /// (`revealUnread`); a position this transcript cannot place is ignored.
    func showUnread(
        after position: UnreadBoundary.Position?, scroll: Bool,
        preferAnswer: Bool = false, previous: TranscriptPosition? = nil
    ) {
        onReturnToPreviousVisibilityChanged?(false)
        places.opened(seen: position, scroll: scroll, preferAnswer: preferAnswer, previous: previous)
        revealUnread()
    }

    /// Find the boundary among the rows now loaded and, once, scroll to it. `rescroll`
    /// scrolls again after something else (a host's history redraw) moved to the bottom.
    func revealUnread(rescroll: Bool = false) {
        places.rowsLoaded(rawItems, rescroll: rescroll)
        positionFooterAndHeading()
        scrollToUnreadContentIfReady()
    }

    private func scrollToUnreadContentIfReady() {
        guard places.isNewLandingPending, let scrollView = enclosingScrollView else { return }
        let viewport = unobstructedViewportHeight(in: scrollView)
        // Wait until the scroll view has laid out before consuming the one-shot scroll.
        guard viewport > 0, bounds.width > 1 else { return }
        let landing = places.takeNewLanding(
            answer: {
                guard !liveTurn.isStreaming, let answer = Narration.leadingAnswerStart(in: items),
                      layoutEngine.entries.indices.contains(answer.index) else { return nil }
                return answer
            },
            boundaryRow: unreadBoundaryRowIndex(), boundaryY: unreadBoundaryY(),
            contentHeight: layoutEngine.totalHeight, viewportHeight: viewport)
        switch landing {
        case .answer(let messageID, let index):
            placeAnswer((messageID, index), in: scrollView, viewport: viewport)
            let top = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
            onReturnToPreviousVisibilityChanged?((previousReadingY() ?? top) < top - 14)
        case .boundary:
            scrollToPreviousOrBoundary(in: scrollView, usePrevious: false)
        case nil:
            break
        }
    }

    private func rowTop(at index: Int) -> CGFloat? {
        layoutEngine.entries.indices.contains(index) ? layoutEngine.entries[index].yOffset : nil
    }

    private func previousReadingY() -> CGFloat? {
        places.previousTop(boundaryY: unreadBoundaryY(), rowTop: rowTop(at:))
    }

    func returnToPreviousPosition() {
        places.dropNewLanding()
        onReturnToPreviousVisibilityChanged?(false)
        if let scrollView = enclosingScrollView { scrollToPreviousOrBoundary(in: scrollView, usePrevious: true) }
    }

    private func scrollToPreviousOrBoundary(in scrollView: NSScrollView, usePrevious: Bool) {
        unpinFromBottom()
        // Twice: mounting replaces estimated heights above the target with measured ones.
        for _ in 0..<2 {
            guard let target = usePrevious ? previousReadingY() : unreadBoundaryY().map(TranscriptPlaces.top)
            else { break }
            scrollClip(toY: target - scrollView.contentInsets.top, in: scrollView)
            mountViews(in: pcodeClipViewportRect)
        }
        refreshJumpToBottomVisibility()
        updateVisibleTurnIfNeeded()
    }

    /// The displayed row unread content starts at: the first new row, or the group/note it folded into.
    func unreadBoundaryRowIndex() -> Int? {
        guard let id = places.firstNewRowID else { return nil }
        let index = itemIndexByID[id]
            ?? groupIDByRawItemID[id].flatMap { itemIndexByID[$0] }
            ?? narrationIDByRawItemID[id].flatMap { itemIndexByID[$0] }
        guard let index, index > 0, layoutEngine.entries.indices.contains(index) else { return nil }
        return index
    }

    /// The middle of the gap above the first new row.
    private func unreadBoundaryY() -> CGFloat? {
        guard let index = unreadBoundaryRowIndex() else { return nil }
        let row = layoutEngine.entries[index]
        let previous = layoutEngine.entries[index - 1]
        let gap = max(0, row.yOffset - (previous.yOffset + previous.height))
        return row.yOffset - gap / 2
    }

    /// Redraw the nesting guides for the mounted rows. Cheap when nothing on screen is
    /// nested: one pass over the mounted range.
    private func updateNestingGuides() {
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let range = lastMountedRange.clamped(to: 0..<items.count)
        let guides = layoutEngine.entries.count != items.count
            ? []
            : nestingGuides(around: range, column: columnMetrics(forAvailableWidth: availableWidth))
        guard guides != shownNestingGuides || nestingGuideAppearance != appearanceGeneration else { return }
        nestingGuideAppearance = appearanceGeneration
        if nestingGuideLayer.superlayer == nil { layer?.addSublayer(nestingGuideLayer) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nestingGuideLayer.show(
                guides, color: ToolRowHeader.nestingGuideColor(theme).cgColor,
                scale: window?.backingScaleFactor ?? layoutEngine.backingScale)
        }
    }

    // MARK: - Live turn and result footers

    /// Space the layout keeps below the last row when there is no footer.
    static let baseBottomPadding: CGFloat = 16
    static let baseTopPadding: CGFloat = 16

    /// Marks where the latest answer starts when the turn's work is left open above it
    /// (`foldsFinishedWork` off). Folded, the answer already stands alone under the prompt.
    private(set) var answerRule: CALayer?
    /// `answerRuleRowID` as of the current rows; reading a turn on every scroll tick is too much.
    private var answerRuleRow: (isKnown: Bool, id: String?) = (false, nil)

    /// The row the rule goes above: the answer, or the write-up a short last message signs off.
    private func answerRuleRowID() -> String? {
        guard let latest = Narration.latestAnswerStart(in: items),
              let last = items.last(where: { Narration.messageID(for: $0) == latest.messageID })
        else { return nil }
        // Only a finished answer gets copy actions: a partial one isn't marked.
        switch last.payload {
        case .answerActions, .prose(_, _, _, true, _, _): break
        default: return nil
        }
        let index = (Narration.fullerReply(before: latest.index, in: items) ?? latest).index
        guard index > 0 else { return nil }
        if case .prompt = items[index - 1].payload { return nil }
        return items[index].id
    }

    /// Drawn in the gap the rows already have, so it never moves one.
    private func positionAnswerRule() {
        let marksAnswer = !foldsFinishedWork && !liveTurn.isStreaming
        if marksAnswer, !answerRuleRow.isKnown { answerRuleRow = (true, answerRuleRowID()) }
        guard marksAnswer, let index = answerRuleRow.id.flatMap({ itemIndexByID[$0] }), index > 0,
              layoutEngine.entries.indices.contains(index)
        else {
            answerRule?.isHidden = true
            return
        }
        let rule: CALayer
        if let existing = answerRule {
            rule = existing
        } else {
            rule = CALayer()
            layer?.addSublayer(rule)
            answerRule = rule
        }
        let column = columnMetrics(forAvailableWidth: max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0))
        let row = layoutEngine.entries[index], previous = layoutEngine.entries[index - 1]
        let y = (previous.yOffset + previous.height + row.yOffset) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rule.isHidden = false
        rule.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.14 : 0.12).cgColor
        rule.frame = CGRect(x: column.originX, y: layoutEngine.roundToPixel(y), width: column.proseWidth, height: 1)
        CATransaction.commit()
    }

    /// Gap between the last row and the footer.
    private static let resultFooterGap: CGFloat = 10

    /// The session's result (`dev/session-display.md`), drawn below the last row and scrolled
    /// with the transcript. It is laid out in the layout engine's bottom padding, so every
    /// pin, hold and height rule treats it as content below the answer: it never sits above
    /// answer text, and so can never move that text by changing on its own.
    private(set) var resultFooterView: NSView?
    private(set) var resultFooterHeight: CGFloat = 0

    private var footerHeight: CGFloat { isTurnLive || hidesRowsBelowEdit ? 0 : resultFooterHeight }

    func installResultFooter(_ view: NSView) {
        guard resultFooterView !== view else { return }
        resultFooterView?.removeFromSuperview()
        resultFooterView = view
        view.isHidden = isTurnLive || hidesRowsBelowEdit
        addSubview(view)
        positionResultFooter()
    }

    func removeResultFooter() {
        guard resultFooterView != nil else { return }
        setResultFooterHeight(0)
        resultFooterView?.removeFromSuperview()
        resultFooterView = nil
    }

    /// The footer's content height changed (0 hides it). A reader following the bottom
    /// follows it, short of the answer hold; a reader anywhere else stays where they are.
    func setResultFooterHeight(_ height: CGFloat) {
        let height = layoutEngine.roundToPixel(max(0, height))
        guard abs(height - resultFooterHeight) > 0.5 else { return }
        if resultFooterHeight == 0 && height > 0 { following.resultArrived() }
        if height == 0 { following.resultLeft() }
        resultFooterHeight = height
        if !isTurnLive { updateFooterLayout() }
    }

    func updateFooterLayout(mayGlide: Bool = false) {
        let height = footerHeight
        layoutEngine.setBottomPadding(
            Self.baseBottomPadding + (height > 0 ? height + Self.resultFooterGap : 0) + agentsTailRoom)
        applyDocumentHeight(
            layoutEngine.totalHeight, scrollOriginDelta: 0,
            pinIfNeeded: following.followsBottom, allowSmoothGlide: mayGlide)
        holdAtResultTopIfNeeded()
        positionResultFooter()
    }

    /// Where the result's top edge sits in the document.
    private var resultFooterTopY: CGFloat {
        layoutEngine.totalHeight - Self.baseBottomPadding - agentsTailRoom - resultFooterHeight
    }

    /// A reader following the bottom when the result lands stops with the result's top near
    /// the top of the viewport, as at an answer, instead of being carried to its end. A
    /// result that fits below what is on screen shows whole and nothing stops.
    private func holdAtResultTopIfNeeded() {
        guard resultFooterHeight > 0, !hidesRowsBelowEdit, let scrollView = enclosingScrollView else { return }
        let limit = resultFooterTopY - scrollView.contentInsets.top - ScrollFollowing.answerTopMargin
        guard following.stopsAtResult(topOriginY: limit, originY: scrollView.contentView.bounds.origin.y)
        else { return }
        reportGlide()
        scrollClip(toY: limit, in: scrollView)
        mountViews(in: pcodeClipViewportRect)
        refreshJumpToBottomVisibility()
    }

    private func positionResultFooter() {
        positionAnswerRule()
        positionAgentsTail()
        guard let footer = resultFooterView else { return }
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let column = columnMetrics(forAvailableWidth: availableWidth)
        // One point tall while empty, so SwiftUI still lays it out and reports a height.
        let frame = CGRect(
            x: column.originX,
            y: layoutEngine.totalHeight - Self.baseBottomPadding - agentsTailRoom - footerHeight,
            width: column.proseWidth,
            height: max(footerHeight, 1))
        if footer.frame != frame { footer.frame = frame }
    }

    // MARK: The agents section

    /// Where the running sub-agents are laid out (`AgentsTail`).
    var agentsTailSlot = AgentsTailSlot()
    /// The section moved, came or went.
    var onAgentsTailPlaced: (() -> Void)?

    // MARK: The live heading

    private(set) var isTurnLive = false
    /// Whether text is arriving, which stands in for the live heading.
    private lazy var textFlow: TextFlow = .init { [weak self] in
        guard let self else { return false }
        // Still typing out what came: it has not gone quiet on screen yet.
        guard !self.reveals.isActive else { return false }
        self.textFlow.stop()
        self.refreshLiveHeading()
        return true
    }
    /// The row the heading stands on.
    private(set) var liveHeadingID: String?
    /// The first row shown as work under the heading (`LiveHeading.firstWorkID`).
    private(set) var firstLiveWorkID: String?
    private(set) lazy var liveHeading: LiveHeadingModel = {
        let model = LiveHeadingModel(style: .init(typography: typography, theme: theme))
        // The row's highlight follows the line's width.
        model.onContentWidthChange = { [weak self] in
            guard let self, let id = self.liveHeadingID else { return }
            (self.mountedViews[id] as? ToolGroupCardView)?.liveHeadingResized()
        }
        return model
    }()
    private(set) var liveHeadingView: NSView?
    /// How far above its row the heading is drawn: the view is still scrolling to the lines a
    /// thought just gained, and the spinner under them would drop a line and drift back up.
    private var liveHeadingLag: CGFloat = 0

    /// A turn started or ended. `makeView` builds the heading's view, one for the whole turn.
    func setTurnLive(_ live: Bool, makeView: (LiveHeadingModel) -> NSView) {
        guard isTurnLive != live else { return }
        if live { endEditFoldForLiveTurn() }
        isTurnLive = live
        textFlow.stop()
        if live {
            liveHeadingView?.removeFromSuperview()
            let view = makeView(liveHeading)
            view.wantsLayer = true
            view.layer?.zPosition = 1
            addSubview(view)
            liveHeadingView = view
        }
        // A result can finish measuring before the turn change reaches us, or vice versa.
        // Keep measuring it, but only show and reserve space for it once the turn is over.
        resultFooterView?.isHidden = live || hidesRowsBelowEdit
        if !live && resultFooterHeight > 0 { following.resultArrived() } else { following.resultLeft() }
        refreshLiveHeading()
        updateFooterLayout()
    }

    /// While the lead only waits for its sub-agents, their section has the spinner.
    private var agentsCarryTurn = false
    private var showsLiveHeading: Bool { isTurnLive && !textFlow.isFlowing && !agentsCarryTurn }

    func setAgentsCarryTurn(_ carry: Bool) {
        guard agentsCarryTurn != carry else { return }
        agentsCarryTurn = carry
        refreshLiveHeading()
    }

    private func textArrived() {
        if isTurnLive, !isReloadingHistory { textFlow.arrived() }
    }

    /// Project again if the heading is where it no longer belongs.
    private func refreshLiveHeading() {
        flushPendingProjection()
        guard (liveHeadingID != nil) != showsLiveHeading else { return }
        syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: true)
    }

    private func placeLiveHeading(in rows: inout [TranscriptItem]) {
        let previous = liveHeadingID
        liveHeadingID = showsLiveHeading ? LiveHeading.place(in: &rows, folds: groupTools) : nil
        if let previous, previous != liveHeadingID { shrinkHolds.headingLeft(previous) }
        firstLiveWorkID = LiveHeading.firstWorkID(under: liveHeadingID, in: rows)
    }

    /// Bring the heading's view in line with the row it stands on.
    private func updateLiveHeading() {
        guard let view = liveHeadingView else { return }
        defer { liveHeading.onPlaced?() }
        guard let id = liveHeadingID, let index = itemIndexByID[id], layoutEngine.entries.indices.contains(index),
              case .toolGroup(let group) = items[index].payload
        else {
            liveHeadingLag = 0
            return liveHeading.show(nil)
        }
        liveHeading.restyle(.init(typography: typography, theme: theme))
        // The thought over it says what is happening, so the line under the spinner is empty.
        let isUnderThought = index > 0 && items[index - 1].isStreamingThought
        liveHeading.show(.init(
            showsPhase: !isUnderThought,
            summary: group.plainSummaryText, canExpand: !group.entries.isEmpty, isExpanded: group.isExpanded,
            hasRunningCall: LiveHeading.hasRunningCall(in: items)))
        let availableWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0)
        let column = columnMetrics(forAvailableWidth: availableWidth)
        let span = rowHorizontalSpan(for: items[index], column: column, availableWidth: availableWidth)
        liveHeadingLag = min(following.glideDistance, isUnderThought ? .greatestFiniteMagnitude : liveHeadingLag)
        if index > 0, let thought = mountedViews[items[index - 1].id] as? ThinkingCardView {
            thought.concealTail(liveHeadingLag)
            liveHeadingLag = thought.concealedTail
        } else {
            liveHeadingLag = 0
        }
        let frame = CGRect(
            x: span.x, y: layoutEngine.entries[index].yOffset - liveHeadingLag, width: span.width,
            height: LiveHeading.height)
        if view.frame != frame { view.frame = frame }
    }

    /// Where the heading is drawn on screen, if there is one.
    private func captureLiveHeadingStart() -> CGFloat? {
        guard liveHeadingID != nil, window != nil, !Motion.appKitReduceMotion, let view = liveHeadingView
        else { return nil }
        return view.frame.minY + Self.inFlightShift(of: view) - (enclosingScrollView?.contentView.bounds.minY ?? 0)
    }

    /// Move the heading from where it was to the row it stands on now, with the rows around it.
    private func glideLiveHeading(from start: CGFloat, _ motion: Motion.Glide) {
        guard liveHeadingID != nil, let view = liveHeadingView else { return }
        let shift = start - (view.frame.minY - (enclosingScrollView?.contentView.bounds.minY ?? 0))
        view.layer?.glideRow(
            from: shift, limit: max(400, enclosingScrollView?.contentView.bounds.height ?? 400), motion)
    }

    private func positionFooterAndHeading() {
        positionResultFooter()
        updateLiveHeading()
    }

    func scrollClip(toY targetY: CGFloat, in scrollView: NSScrollView) {
        let viewport = TranscriptViewport(scrollView)
        let maxOriginY = viewport.bottomOriginY(documentHeight: max(frame.size.height, layoutEngine.totalHeight))
        finishWidthSettling()
        moveClip(
            to: CGPoint(x: scrollView.contentView.bounds.origin.x, y: min(max(-viewport.topInset, targetY), maxOriginY)),
            in: scrollView)
    }

    /// Scroll without it reading as the reader scrolling.
    func moveClip(to origin: CGPoint, in scrollView: NSScrollView) {
        isApplyingDocumentHeight = true
        scrollView.contentView.scroll(to: origin)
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

    func navigationPosition(snapshotBottom: Bool = false) -> TranscriptPosition? {
        guard let scrollView = enclosingScrollView else { return nil }
        if !snapshotBottom && following.followsBottom { return .bottom }
        guard let id = currentVisibleTurnID(),
              let turnTop = places.row(ofTurn: id).flatMap(rowTop(at:)) else { return nil }
        let top = scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top
        return .turn(id, offset: top - turnTop)
    }

    /// Scroll the transcript to the prompt row anchored to `turnID`, unpinning sticky-bottom.
    /// Returns `true` if a matching turn row was found and scrolled to.
    @discardableResult
    func scrollToTurn(_ turnID: String, offset: CGFloat = -12) -> Bool {
        showRowsBelowEdit { $0.isMainTurnPrompt && $0.turnID == turnID }
        guard !turnID.isEmpty,
              let scrollView = enclosingScrollView,
              let idx = places.row(ofTurn: turnID),
              layoutEngine.entries.indices.contains(idx)
        else { return false }

        // A jump lands on rows the settle window would mount without their overscan band.
        finishWidthSettling()
        unpinFromBottom()
        // An explicit jump outranks the one-shot scroll to unread rows still waiting on layout.
        places.dropNewLanding()

        let initialY = layoutEngine.entries[idx].yOffset
        scrollClip(toY: initialY - scrollView.contentInsets.top + offset, in: scrollView)
        mountViews(in: pcodeClipViewportRect)

        // Refine after mounting replaces estimated heights with measured heights.
        if layoutEngine.entries.indices.contains(idx) {
            let measuredY = layoutEngine.entries[idx].yOffset
            if abs(measuredY - initialY) > 1 {
                scrollClip(toY: measuredY - scrollView.contentInsets.top + offset, in: scrollView)
                mountViews(in: pcodeClipViewportRect)
            }
        }

        refreshJumpToBottomVisibility()
        if places.show(turn: turnID) { onVisibleTurnChanged?(turnID) }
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

        unpinFromBottom()
        places.dropNewLanding()

        expandOwners(ofRow: targetID)

        guard let index = itemIndexByID[targetID] else { return false }

        scrollItemToVisible(at: index)
        mountViews(in: pcodeClipViewportRect)
        flashHighlightedRow(id: targetID)
        refreshJumpToBottomVisibility()
        return true
    }

    /// Expand owning tool groups or parent sub-agent rows until the target is mounted: at
    /// the deepest a sectioned stretch's rollup, a work group, a tool group and a parent.
    private func expandOwners(ofRow targetID: String) {
        showRowsBelowEdit { $0.id == targetID }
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
                rawItems[rawOwnerIdx] = TranscriptItem(
                    id: ownerID,
                    payload: .tool(ownerCall, isExpanded: true),
                    spacingAfter: rawItems[rawOwnerIdx].spacingAfter,
                    revision: rawItems[rawOwnerIdx].revision &+ 1,
                    depth: rawItems[rawOwnerIdx].depth)
                syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
                expansions += 1
            } else if !folding.isGroupOpen(ownerID) {
                folding.revealGroup(ownerID)
                syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
                expansions += 1
            } else {
                break
            }
        }
    }

    /// Open what is folded over a session search's match, mark its words through the turn and
    /// scroll to it (once this has a size). False while the turn isn't loaded.
    @discardableResult
    func revealSearchMatch(_ match: SearchMatch) -> Bool {
        guard let start = rawItems.firstIndex(where: { $0.turnID == match.turnID }) else { return false }
        let end = rawItems[(start + 1)...].firstIndex(where: ToolGrouper.Projection.startsSegment)
            ?? rawItems.endIndex
        let targetID = rawItems[match.bestRow(in: rawItems[start..<end]) ?? start].id

        unpinFromBottom()
        places.dropNewLanding()
        places.dropAnswerLanding()
        expandOwners(ofRow: targetID)
        var shownID = targetID
        if itemIndexByID[targetID] == nil, let noteID = narrationIDByRawItemID[targetID] {
            folding.openNote(noteID)
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: false)
            if itemIndexByID[targetID] == nil { shownID = noteID }
        }
        if let index = itemIndexByID[shownID], case .tool(let call, false) = items[index].payload, call.canExpand,
           match.terms.count(in: plainTextForCopy(at: index)) == 0 {
            toggleToolExpansion(id: shownID)
        }

        searchMark = match
        places.awaitMatch(inRow: shownID)
        enclosingScrollView?.needsLayout = true
        scrollToPendingMatch()
        return true
    }

    private func scrollToPendingMatch() {
        guard let match = searchMark, let scrollView = enclosingScrollView,
              unobstructedViewportHeight(in: scrollView) > 0, bounds.width > 1,
              let rowID = places.takeMatchRow() else { return }
        guard let index = itemIndexByID[rowID] else {
            scrollToTurn(match.turnID)
            return
        }
        let range = match.terms.ranges(in: plainTextForCopy(at: index)).first
        if items[index].turnID == match.turnID {
            // The prompt reads best from the top of its turn, unless the match is further down it.
            scrollToTurn(match.turnID)
            let bottom = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
                + unobstructedViewportHeight(in: scrollView)
            guard let range, let word = characterRects(forItemAt: index, localRange: range).first,
                  word.maxY > bottom else { return }
        }
        scrollItemToVisible(at: index, localRange: range)
        refreshJumpToBottomVisibility()
    }

    /// The display rows whose words `searchMark` marks: the matched turn's.
    private func searchMarkRows() -> Range<Int>? {
        guard let searchMark, let start = places.row(ofTurn: searchMark.turnID)
        else { return nil }
        let end = items[(start + 1)...].firstIndex(where: ToolGrouper.Projection.startsSegment) ?? items.endIndex
        return start..<end
    }

    private func updateSearchMarks() {
        let rows = searchMarkRows()
        for (id, rowView) in mountedViews {
            guard let index = itemIndexByID[id] else { continue }
            rowView.setMarkedTerms(rows?.contains(index) == true ? searchMark?.terms : nil)
        }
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
        anim.duration = Motion.scaled(0.65)
        anim.timingFunction = Motion.easeOut
        overlay.add(anim, forKey: "pcode.row.revealFlash")
        CATransaction.commit()
    }

    /// Compute which tagged turn currently owns the visible viewport.
    func currentVisibleTurnID() -> String? {
        guard let scrollView = enclosingScrollView else { return nil }
        return places.turn(
            isAtBottom: following.isNearBottom(distanceFromBottom(in: scrollView)),
            probeY: scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top + 40,
            rowTop: rowTop(at:))
    }

    func updateVisibleTurnIfNeeded() {
        let current = currentVisibleTurnID()
        if places.show(turn: current) { onVisibleTurnChanged?(current) }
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
        for case let card as ThinkingCardView in mountedViews.values {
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
            let wasFollowing = following.paneLeft()
            completeAllReveals()
            stopDisplayLink()
            if wasFollowing {
                reportGlide()
                markUnreadIfOverflowedWhilePaused()
                refreshJumpToBottomVisibility()
            }
            return
        }
        guard !isPaneActive else { return }
        isPaneActive = true
        // The open paragraph isn't redrawn while away, and its text may have paused since.
        if liveTurn.message != nil { scheduleTextPause() }

        guard following.mode == .pausedAway else { return }
        completeAllReveals()
        if textSelection.isDragging || following.isLiveScrolling || textSelection.hasSelectedText {
            unpinFromBottom()
            return
        }
        let dist = enclosingScrollView.map { contentDistanceFromBottom(in: $0) } ?? 0
        switch following.paneReturned(distanceFromBottom: dist, isLive: followsLiveOutput) {
        case .land:
            refreshJumpToBottomVisibility()
            if dist > 0.5 { settleAtTrueBottom() }
        case .follow:
            refreshJumpToBottomVisibility()
        case .dwell(let timer):
            refreshJumpToBottomVisibility()
            schedule(timer)
        }
    }

    /// Complete an active return-to-pane dwell immediately and begin a gentle resume glide.
    func completeResumingDwellIfNeeded() {
        guard isPaneActive, following.mode == .resumingDwell else { return }
        if textSelection.isDragging || following.isLiveScrolling || textSelection.hasSelectedText {
            unpinFromBottom()
            return
        }
        following.dwellOver()
        refreshJumpToBottomVisibility()
        if let scrollView = enclosingScrollView { catchUpToBottom(in: scrollView) }
    }

    private func schedule(_ dwell: ScrollFollowing.DwellTimer) {
        guard dwell.delay > 0 else { return completeResumingDwellIfNeeded() }
        let timer = Timer(timeInterval: dwell.delay, repeats: false) { [weak self] _ in
            guard let self, following.isDue(dwell) else { return }
            completeResumingDwellIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func completeAllReveals() {
        clearReveals(reveals.finish())
    }

    /// Leave no mask on rows that show in full.
    private func clearReveals(_ finished: [TranscriptReveals.Update]) {
        for update in finished {
            guard let rowView = mountedViews[update.itemID] else { continue }
            rowView.primaryTextView?.inkSweepFrontier = nil
            rowView.setCurtainRevealProgress(nil)
        }
    }

    /// Whether any of the row is inside the part of the viewport the reader can see.
    func isRevealRowInView(_ itemID: String) -> Bool {
        revealWindow.shows(rowSpan(itemID))
    }

    private func rowSpan(_ itemID: String) -> TranscriptReveals.RowSpan? {
        guard let idx = itemIndexByID[itemID], layoutEngine.entries.indices.contains(idx) else { return nil }
        let entry = layoutEngine.entries[idx]
        return .init(top: entry.yOffset, bottom: entry.yOffset + entry.height)
    }

    /// Finish every queued reveal whose row the reader cannot see, leaving no mask on it.
    private func completeUnseenReveals() {
        guard reveals.isActive else { return }
        let window = revealWindow
        clearReveals(reveals.finish { !window.shows(rowSpan($0)) })
    }

    /// A turn just ended. Reveals still queued below a reader who scrolled up (or is held at
    /// the answer's top) would otherwise wait there and play when they scroll down. A view
    /// following the bottom keeps its queue: the glide in flight brings those rows on screen.
    private func completeUnseenRevealsUnlessFollowing() {
        guard following.mode != .pinnedToBottom else { return }
        completeUnseenReveals()
    }

    private func markUnreadIfOverflowedWhilePaused() {
        guard following.isPaused, let scrollView = enclosingScrollView,
              !following.isNearBottom(contentDistanceFromBottom(in: scrollView)) else { return }
        noteUnread()
    }

    /// Run `body` (which measures and mounts rows) so a pinned view ends on the content's true
    /// bottom: rows that come out shorter than their estimates leave no blank slack below.
    func settlingAtTrueBottom(_ body: () -> Void) {
        following.dropSlack()
        following.beginSettling()
        defer { following.endSettling() }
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
        guard following.followsBottom else { return }
        if fitEditFoldRoom() { return settleAtTrueBottom() }
        applyDocumentHeight(layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: true, allowSmoothGlide: false)
        mountViews(in: pcodeClipViewportRect)
    }

    /// Explicitly unpin sticky-bottom tracking (e.g. Find jump or programmatic scroll-up).
    func unpinFromBottom() {
        following.readerTookOver()
        reportGlide()
        if !followsLiveOutput { completeUnseenReveals() }
        refreshJumpToBottomVisibility()
    }

    private func noteUnread() {
        following.noteUnread()
        refreshJumpToBottomVisibility()
    }

    /// Re-evaluate the control from the current distance and unread state. Cheap: the callback
    /// only fires on a change, so call it after anything that moves the bottom or viewport.
    func refreshJumpToBottomVisibility() {
        let scrollView = enclosingScrollView
        let liveEndIsBelow = !isTurnLive ? nil : (scrollView.map { distanceFromBottom(in: $0) } ?? 0)
            >= Self.baseBottomPadding + ToolRowHeader.height
        let change = following.jumpChange(
            viewport: scrollView.map(TranscriptViewport.init),
            contentHeight: layoutEngine.totalHeight,
            distance: scrollView.map { contentDistanceFromBottom(in: $0) } ?? 0,
            liveEndIsBelow: liveEndIsBelow)
        if let visible = change { onJumpToBottomVisibilityChanged?(visible) }
    }

    /// Update typography or theme, invalidating heights while preserving the top-visible scroll anchor.
    func updateAppearance(typography newTypography: TypographySnapshot, theme newTheme: TranscriptTheme) {
        let needsRemeasure = newTypography != typography
        let themeChanged = newTheme != theme
        guard needsRemeasure || themeChanged else { return }
        typography = newTypography
        theme = newTheme
        if themeChanged { reveals.look.params.tintColor = newTheme.accent }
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
        let targetHeight = following.documentHeight(
            contentHeight: layoutEngine.totalHeight, unobstructedHeight: unobstructedH)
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
            if following.followsBottom {
                settlingAtTrueBottom {
                    layoutEngine.invalidateAllMeasurements()
                    remountVisibleViews()
                }
            } else {
                following.dropSlack()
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

    /// Once the reader scrolls up, trim slack the viewport no longer reaches into, so the
    /// document ends at the content again and scrolling back down re-pins at the last line.
    /// Only blank space below the viewport is removed, so nothing on screen moves.
    private func trimBottomSlackAfterUserScroll(in scrollView: NSScrollView) {
        guard following.mode == .userScrolledUp else { return }
        trimUnreachedBottomSlack(in: scrollView)
    }

    private func trimUnreachedBottomSlack(in scrollView: NSScrollView) {
        guard let targetHeight = following.trimUnreachedSlack(
            contentHeight: layoutEngine.totalHeight, viewport: .init(scrollView)) else { return }
        isApplyingDocumentHeight = true
        frame.size = CGSize(width: frame.width, height: targetHeight)
        lastClipOriginY = scrollView.contentView.bounds.origin.y
        isApplyingDocumentHeight = false
        positionResultFooter()
    }

    // MARK: - Scroll Notifications (called by TranscriptScrollView)

    func handleWillStartLiveScroll() {
        // Rows entering at the top must be measured in the overscan band, where the scroll
        // origin can absorb their new height, not across the edge.
        finishWidthSettling()
        following.readerStartedScrolling()
        reportGlide()
        places.dropNewLanding()
        if !followsLiveOutput { completeUnseenReveals() }
        refreshJumpToBottomVisibility()
        lastClipOriginY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
    }

    func handleDidEndLiveScroll() {
        guard let scrollView = enclosingScrollView else { return }
        following.readerStoppedScrolling(distanceFromBottom: distanceFromBottom(in: scrollView))
        refreshJumpToBottomVisibility()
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
            // Only re-pin an inactive pane for genuine reader scroll wheel input, not AppKit
            // clip clamping when the window grows or a bottom shell closes.
            let move = following.moved(
                by: delta, distanceFromBottom: dist,
                canPin: isPaneActive || NSApp?.currentEvent?.type == .scrollWheel)
            if move.changedGlide { reportGlide() }
            if move.reachedBottom { refreshJumpToBottomVisibility() }
            if move.leftBottom, !followsLiveOutput { completeUnseenReveals() }
            // The reader's own move, not AppKit clamping the origin through a resize.
            if following.isLiveScrolling
                || NSApp?.currentEvent.map({ Self.settleEndingEventTypes.contains($0.type) }) == true
            {
                following.releaseAnswer()
                places.dropPendingJumps()
            } else if move.reachedBottom, following.isHoldingAnswer {
                // A held view grew and AppKit clamped it to the bottom, which follows again.
                // The answer was not read past, so it can still hold.
                following.releaseAnswer()
                following.holdAgain()
            }
            // Only the user's own scrolling: streaming follows the bottom by itself.
            if !move.isUp, following.isNearBottom(dist), NSApp.currentEvent?.type == .scrollWheel {
                onUserScrolledToEnd?()
            }
            lastClipOriginY = originY
            trimBottomSlackAfterUserScroll(in: scrollView)
            // Ordinary (non-streaming) scrolling also shows/hides the control by distance.
            refreshJumpToBottomVisibility()
        }
        if shouldFinishWidthSettling {
            finishWidthSettling()
        }
        mountViewsUnlessCovered(in: pcodeClipViewportRect)
        pinTableHeaders()
        updateVisibleTurnIfNeeded()
        if reveals.isActive, window != nil {
            ensureDisplayLinkRunning()
        }
    }

    // MARK: - Mounting & Reuse Pool

    private func unobstructedViewportHeight(in scrollView: NSScrollView?) -> CGFloat {
        scrollView.map { TranscriptViewport($0).unobstructedHeight } ?? 0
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
        let selection: TranscriptSelection?
        let hoveredItemID: String?
        let bottomSlack: CGFloat
        let stickyMode: StickyBottomState.Mode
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
    private var textPauseTimer: DispatchWorkItem?
    private var isMountedStateResetScheduled = false
    /// Top-level mounts `mountViewsUnlessCovered` ran and skipped (for tests).
    private(set) var coveredMountRequestCounts = (mounted: 0, skipped: 0)

    private func mountedState(for requestedRect: NSRect) -> MountedState? {
        // Animating rows change on their own between calls; always walk them.
        guard !items.isEmpty, !reveals.isActive, shrinkHolds.isEmpty, !following.isSettling,
              !following.isGliding, !isReloadingHistory
        else { return nil }
        return MountedState(
            range: layoutEngine.visibleRange(in: mountingRect(including: requestedRect)),
            viewport: pcodeClipViewportRect,
            boundsSize: bounds.size,
            appearanceGeneration: appearanceGeneration,
            selection: textSelection.selection,
            hoveredItemID: hoveredItemID,
            bottomSlack: following.bottomSlack,
            stickyMode: following.mode,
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

    func mountViews(in requestedRect: NSRect, pass: Int = 0) {
        // `reloadHistory` rebuilds the display from `rawItems` once, when it finishes.
        guard !isReloadingHistory, !defersMounts else { return }
        // Parked off screen with its rows let go: they come back when it joins a window again.
        guard !(isParkedUnmounted && window == nil) else { return }
        // Recorded last, after every nested pass and deferred fix-up below.
        defer { if pass == 0 { recordMountedState(for: requestedRect) } }
        // Rows may have moved or been re-configured: a peek must not outlive its row's look.
        defer { if pass == 0 { validateRowPeek() } }
        defer { if pass == 0 { pinTableHeaders() } }
        defer { if pass == 0 { placeAskButton() } }
        let rect = mountingRect(including: requestedRect)
        // Rows above these change height as they mount and stream.
        defer { if pass == 0 { positionFooterAndHeading() } }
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

        let markedRows = searchMarkRows()
        let viewportTop = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let viewportHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        releaseShrinkHolds(viewportTop: viewportTop, viewportHeight: viewportHeight)
        var accumulatedScrollDelta: CGFloat = 0
        // While pinned, how far rows wholly above the viewport moved what is on screen
        // (estimates corrected as rows scroll into the overscan band, mostly).
        var pinnedShiftAbove: CGFloat = 0

        for idx in range {
            let item = items[idx]
            let rowView: any TranscriptRowHosting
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
            let rowCanExpandWidth = canExpandRowWidth(for: item, column: column)
                || canExpandStandaloneImage(for: item, column: column)
            let rowIsWidthExpanded = isWidthExpanded(item)
            let targetState = AppliedRowState(
                itemID: item.id,
                revision: item.revision,
                width: effectiveWidth,
                appearanceGeneration: appearanceGeneration,
                canExpandWidth: rowCanExpandWidth,
                isWidthExpanded: rowIsWidthExpanded,
                tableSort: tableSorts[item.id])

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
                    spanX: span.x,
                    column: column,
                    bandColumn: isFullBleedBand ? (column.originX, column.proseWidth) : nil)
                appliedStates[item.id] = targetState
                checkReferences(in: rowView)

                let pinned = following.followsBottom || following.isSettlingAtBottom
                let before = layoutEngine.entries[idx]
                let holdsShrink = shrinkHolds.holds(
                    idx, measured: measured, rows: items, entries: layoutEngine.entries,
                    viewportTop: viewportTop + accumulatedScrollDelta, viewportHeight: viewportHeight)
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
                if let revealState = reveals.state(of: item.id) {
                    switch revealState.style {
                    case .inkSweep:
                        let span = rowView.primaryTextView?.totalInkSweepLength ?? max(120, measured * 4)
                        reveals.measured(item.id, extent: span)
                    case .curtain:
                        reveals.measured(item.id, extent: measured)
                    }
                }
            } else {
                let len = rowView.selectableTextLength
                rowView.setSelectedRange(textSelection.selection?.localRange(forItem: idx, utf16Length: len))
            }

            rowView.setMarkedTerms(markedRows?.contains(idx) == true ? searchMark?.terms : nil)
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
            if let codeView = rowView as? CodeBlockView {
                updateQuoteBars(codeView, at: idx, frame: targetFrame, column: column)
            }
            if let figureView = rowView as? FigureRowView {
                figureView.setControlOriginX(max(0, column.originX - span.x))
            }

            // Apply active reveal state (or clear if fully revealed).
            if let revealState = reveals.state(of: item.id) {
                switch revealState.style {
                case .inkSweep:
                    applyRevealLook(to: rowView.primaryTextView)
                    rowView.primaryTextView?.inkSweepFrontier = revealState.frontier
                    rowView.setCurtainRevealProgress(nil)
                case .curtain:
                    rowView.primaryTextView?.inkSweepFrontier = nil
                    rowView.setCurtainRevealProgress(
                        revealState.curtainProgress, effect: reveals.look.blockEffect, params: reveals.look.params)
                }
            } else {
                rowView.primaryTextView?.inkSweepFrontier = nil
                rowView.setCurtainRevealProgress(nil)
            }
            if isFreshMount, let prompt = rowView as? PromptRowView,
               let start = promptArrivals.start(of: item.id, at: CACurrentMediaTime()) {
                prompt.playArrival(startedAt: start)
            }
        }

        let unobstructedH = unobstructedViewportHeight(in: enclosingScrollView)
        let targetHeight = following.documentHeight(
            contentHeight: layoutEngine.totalHeight, unobstructedHeight: unobstructedH)
        let slackNeedsConsume = following.growthFillsSlack(to: layoutEngine.totalHeight)
        let settlingPin = following.isSettlingAtBottom
        let needsSettlingPin = settlingPin
            && (following.isGliding || (enclosingScrollView.map { abs(distanceFromBottom(in: $0)) > 0.5 } ?? false))
        if abs(bounds.height - targetHeight) > 0.5 || abs(accumulatedScrollDelta) > 0.5 || slackNeedsConsume || needsSettlingPin {
            let pinOnApply = following.followsBottom || settlingPin
            applyDocumentHeight(
                layoutEngine.totalHeight,
                scrollOriginDelta: accumulatedScrollDelta,
                pinIfNeeded: pinOnApply,
                allowSmoothGlide: !following.isSettling,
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
    private var measuringViews: [TranscriptItem.Kind: any TranscriptRowHosting] = [:]
    private var isOffscreenMeasuringScheduled = false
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
            if self.following.isLiveScrolling || self.inLiveResize || self.isWidthSettling || self.isReloadingHistory
                || self.following.isSettling || self.following.isGliding || self.displayLink != nil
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
        if following.followsBottom,
           !following.isGliding,
           !following.isSettling,
           !inLiveResize,
           !isWidthSettling,
           let scrollView = enclosingScrollView,
           !scrollView.needsLayout,
           !scrollView.contentView.needsLayout,
           !hasUnreconciledClipHeight(in: scrollView),
           !following.isNearBottom(distanceFromBottom(in: scrollView))
        {
            following.unpin()
            refreshJumpToBottomVisibility()
        }
        let pinned = following.followsBottom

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
        let skipAbove = following.growthFillsSlack
        attributedCache.isMeasuringOffscreen = true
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
            if mountedViews[item.id] != nil || reveals.state(of: item.id) != nil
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
                spanX: span.x,
                column: column,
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
        attributedCache.isMeasuringOffscreen = false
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
        positionFooterAndHeading()
        updateVisibleTurnIfNeeded()
        return (measuredCount, windowExhausted)
    }

    /// Let held rows shrink once that can no longer move answer text on screen.
    private func releaseShrinkHolds(viewportTop: CGFloat, viewportHeight: CGFloat) {
        let released = shrinkHolds.release(
            rows: items, entries: layoutEngine.entries, index: { itemIndexByID[$0] },
            viewportTop: viewportTop, viewportHeight: viewportHeight)
        for index in released {
            appliedStates.removeValue(forKey: items[index].id)
            layoutEngine.markUnmeasured(at: index)
        }
    }

    private func measuringView(for kind: TranscriptItem.Kind) -> any TranscriptRowHosting {
        if let view = measuringViews[kind] { return view }
        let view = dequeueRowView(for: kind)
        measuringViews[kind] = view
        return view
    }

    /// Every collapsed tool, edit and group row (running or settled, sub-agent or job) is
    /// one quiet line, so a run of them stacks flush into an even list. Being stackable
    /// never depends on running state, so a call settling in place never shifts spacing.
    nonisolated private static func isStackableTool(_ item: TranscriptItem) -> Bool {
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
    nonisolated static func normalizeStackedToolSpacings(_ list: inout [TranscriptItem]) {
        guard list.count > 1 else { return }
        for i in 0..<(list.count - 1) where stacksFlush(list[i], onto: list[i + 1]) {
            list[i] = list[i].withSpacingAfter(0)
        }
    }

    /// Whether `item` and the row after it stack with no gap. A sectioned stretch's rollup
    /// keeps the gap above it, so it reads apart from the sections rather than as their
    /// last row. Running rows still stack flush under it: a row leaving that tail for its
    /// section then leaves the stretch exactly as tall as it was.
    nonisolated private static func stacksFlush(_ item: TranscriptItem, onto next: TranscriptItem) -> Bool {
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

    private func baseSpacingAfter(for item: TranscriptItem, at index: Int) -> CGFloat {
        if LiveHeading.isOwnRow(item) { return LiveHeading.spacingAfter(isLast: index == items.count - 1) }
        if groupTools, (index + 1) < items.count, items[index + 1].depth > item.depth {
            switch item.payload {
            case .tool(_, let isExpanded):
                return ToolGrouper.parentSpacingAfter(isExpanded: isExpanded)
            case .toolGroup(let payload) where payload.isExpanded:
                return 4
            default:
                break
            }
        }
        if isListedInSection(at: index) {
            // The last row of one section, ahead of the next one's heading.
            if (index + 1) < items.count, case .note(_, let tone) = items[index + 1].payload, tone.isHeading {
                return ToolGrouper.sectionGap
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
        _ rowView: any TranscriptRowHosting,
        item: TranscriptItem,
        index: Int,
        width: CGFloat,
        spanX: CGFloat,
        column: Column,
        bandColumn: (originX: CGFloat, width: CGFloat)? = nil
    ) -> CGFloat {
        let selection = textSelection.selection
        switch (rowView, item.payload) {
        case (let view as PromptRowView, .prompt(let label, let text, let isSide)):
            view.pasteboard = textSelection.pasteboard
            var event = shownEventCard(item)
            if folding.isEventToggled(item.id) { event?.expanded.toggle() }
            let sideTint = isSide || item.fromSide
            let splitQuotes = (event == nil && !TranscriptItem.usesMarkdown(forSource: item.promptSource))
                ? QuotedPrompt.split(of: text)?.quotes ?? []
                : []
            let answeredQuestions = (event == nil && !TranscriptItem.usesMarkdown(forSource: item.promptSource) && splitQuotes.isEmpty)
                ? (AnsweredQuestion.parse(text) ?? [])
                : []
            let attr = cachedPromptAttributedString(
                for: item.id,
                label: label,
                text: text,
                isSide: sideTint,
                promptSource: item.promptSource)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let actions = isSide ? nil : menus.turnRowActions(forItemAt: index, in: items)
            let siblings = isSide ? nil : menus.promptSiblingActions(for: item.turnID)
            return view.configure(
                attributedText: attr,
                isSidePrompt: sideTint,
                style: promptStyle,
                width: width,
                theme: theme,
                selectedRange: localSel,
                bandColumn: bandColumn,
                promptText: item.promptSource == "event_group" || event?.isThreadLine == true ? "" : text,
                promptLabel: (splitQuotes.isEmpty && answeredQuestions.isEmpty) ? "" : label,
                quotes: splitQuotes,
                expandedQuotes: folding.expandedQuotes(for: item.id),
                answers: answeredQuestions,
                typography: typography,
                images: item.promptSource.isEmpty ? PromptImages.files(in: text) : [],
                lines: item.promptSource.isEmpty ? SentLines.shown(in: text, row: item.id) : [],
                rowID: item.id,
                showsImages: !attributedCache.isMeasuringOffscreen,
                onToggleQuote: splitQuotes.isEmpty ? nil : { [weak self] quoteIndex in
                    self?.togglePromptQuote(itemID: item.id, quoteIndex: quoteIndex)
                },
                onOpenLines: openLines,
                onAskAbout: onAskAbout,
                turnActions: actions,
                siblingActions: siblings,
                event: event,
                onToggleEvent: { [weak self] in self?.toggleEvent(id: item.id) },
                onOpenEvent: onOpenEvent.map { [source = event?.source ?? item.promptSource, target = eventTarget(of: item),
                                                messageID = threadMessageID(for: item)] open in
                    { open(source, target, messageID) }
                })

        case (let view as ProseRowView, .prose(let markdown, let refDefs, let copyMarkdown, let showCopyButton, let indent, let quoteCopyText)):
            view.pasteboard = textSelection.pasteboard
            let attr = cachedProseAttributedString(
                for: item.id,
                markdown: markdown,
                referenceDefinitions: refDefs,
                indent: indent)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let actions = showCopyButton
                ? menus.turnRowActions(forItemAt: index, in: items, copyMarkdown: copyMarkdown)
                : nil
            let files = markdown.contains("![")
                ? MarkdownImage.files(in: attr, directory: pathLinkBaseDirectories.first) : []
            let previews = imagePreviews(files, row: item.id)
            let standaloneMaxImageWidth: CGFloat? = (
                item.depth == 0 && index < liveWorkStart && indent == .none
                    && quoteCopyText?.isEmpty != false && files.count == 1
                    && MarkdownImage.replacesText(attr, with: previews)
            ) ? max(1, column.wideWidth - ProseRowView.textInsetX * 2) : nil
            return view.configure(
                attributedText: attr,
                copyMarkdown: copyMarkdown,
                showCopyButton: showCopyButton,
                quoteCopyText: quoteCopyText,
                width: width,
                theme: theme,
                selectedRange: localSel,
                turnActions: actions,
                images: previews,
                imageMaxWidth: standaloneMaxImageWidth,
                // Offscreen measurements need the same space but must not decode anything.
                showsImages: !attributedCache.isMeasuringOffscreen,
                onToggleImage: { [weak self] in self?.toggleImage($0, inRow: item.id) })

        case (let view as AnswerActionsRowView, .answerActions(let copyMarkdown)):
            view.pasteboard = textSelection.pasteboard
            let actions = menus.turnRowActions(forItemAt: index, in: items, copyMarkdown: copyMarkdown)
            return view.configure(
                copyMarkdown: copyMarkdown,
                width: width,
                theme: theme,
                turnActions: actions)

        case (let view as CodeBlockView, .codeBlock(let lang, let code, let fullCopy, let showHeader, _, _)):
            let localSel = selection?.localRange(forItem: index, utf16Length: (code as NSString).length)
            let canExpandWidth = showHeader && canExpandRowWidth(for: item, column: column)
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
                selectedRange: localSel,
                canExpandWidth: canExpandWidth,
                isWidthExpanded: isWidthExpanded(item),
                onToggleWidth: canExpandWidth ? { [weak self] in self?.toggleRowWidth(for: item.id) } : nil)

        case (let view as FigureRowView, .codeBlock(_, let code, _, _, _, _)):
            guard let figure = item.figure else { return 0 }
            let canExpandWidth = canExpandRowWidth(for: item, column: column)
            return view.configure(
                figure: figure,
                sourceLength: (code as NSString).length,
                sizes: imagePreviews.sizes(in: figure, row: item.id),
                width: width,
                theme: theme,
                draws: !attributedCache.isMeasuringOffscreen,
                ask: onAskAbout,
                layout: imagePreviews.layout(
                    of: figure, row: item.id, width: width, isDrawn: !attributedCache.isMeasuringOffscreen),
                isChosen: imagePreviews.chosenLayouts[item.id] != nil,
                controlOriginX: max(0, column.originX - spanX),
                canExpandWidth: canExpandWidth,
                isWidthExpanded: isWidthExpanded(item),
                onToggleWidth: canExpandWidth ? { [weak self] in self?.toggleRowWidth(for: item.id) } : nil,
                choose: { [weak self] in self?.showComparison(as: $0, inRow: item.id) })

        case (let view as TableBlockView, .table(let table)):
            let localSel = selection?.localRange(forItem: index, utf16Length: (table.plainText as NSString).length)
            let canExpandWidth = canExpandRowWidth(for: item, column: column)
            return view.configure(
                table: table,
                sort: tableSorts[item.id],
                width: width,
                metrics: naturalMeasure(for: item).tableMetrics,
                typography: typography,
                theme: theme,
                documentView: self,
                selectedRange: localSel,
                canExpandWidth: canExpandWidth,
                isWidthExpanded: isWidthExpanded(item),
                onToggleWidth: canExpandWidth ? { [weak self] in self?.toggleRowWidth(for: item.id) } : nil)

        case (let view as ToolCardView, .tool(let call, let isExpanded)):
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
                agentCard: agentCardLink(itemID: item.id, call: call),
                onToggle: { [weak self] in self?.pressToolRow(id: item.id) },
                onInspect: inspectAction,
                showsAll: fullCommandIDs.contains(item.id),
                onShowAll: { [weak self] in self?.toggleFullCommand(id: item.id) })

        case (let view as ToolGroupCardView, .toolGroup(let payload)):
            let attr = cachedToolGroupAttributedString(for: item.id, payload: payload)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            let groupInspect = groupInspectAction(at: index, item: item, payload: payload)
            return view.configure(
                payload: payload,
                groupID: item.id,
                attributedText: attr,
                width: width,
                lineHeight: ToolGroupCardView.lineHeight(typography),
                theme: theme,
                selectedRange: localSel,
                typography: typography,
                onToggle: { [weak self] in
                    self?.toggleToolGroupExpansion(id: item.id)
                },
                onInspect: groupInspect?.action,
                inspectTooltip: groupInspect?.tooltip,
                fadeSummaryOnAbsorb: TranscriptPreferences.shared.foldSummaryFade,
                liveHeading: payload.isLiveHeading ? liveHeading : nil)

        case (let view as DiffCardView, .diff(let payload, let isExpanded)):
            let attr = isExpanded
                ? cachedDiffAttributedString(for: item.id, payload: payload)
                : NSAttributedString()
            let localSel = isExpanded ? selection?.localRange(forItem: index, utf16Length: attr.length) : nil
            let inspectAction = diffInspectAction(payload: payload)
            let inspectFileAction = diffOpenFileAction(payload: payload)
            let canExpandWidth = isExpanded && canExpandRowWidth(for: item, column: column)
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
                onInspectFile: inspectFileAction,
                canExpandWidth: canExpandWidth,
                isWidthExpanded: isWidthExpanded(item),
                onToggleWidth: canExpandWidth ? { [weak self] in self?.toggleRowWidth(for: item.id) } : nil)

        case (let view as ThinkingCardView, .thinking(let thinking)):
            view.setEnvironmentVisible(isPaneOnScreen)
            let attr = cachedThinkingAttributedString(for: item.id, thinking: thinking)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                thinking: thinking,
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel,
                look: thoughtLook(of: item),
                foldsByItself: foldsThoughts,
                onToggle: { [weak self] in self?.toggleLine(id: item.id) })

        case (let view as NoteRowView, .note(let text, let tone)):
            let attr = cachedNoteAttributedString(for: item.id, text: text, tone: tone)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                selectedRange: localSel,
                tone: tone,
                typography: typography)

        case (let view as StatusRowView, .status(let status)):
            let attr = cachedStatusAttributedString(for: item.id, status: status)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                selectedRange: localSel)

        case (let view as ContinuationRowView, .continuation(let kind)):
            let attr = cachedContinuationAttributedString(for: item.id, kind: kind)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel)

        case (let view as ContinuationRowView, .fork(let mark)):
            let attr = cachedForkAttributedString(for: item.id, mark: mark)
            let localSel = selection?.localRange(forItem: index, utf16Length: attr.length)
            return view.configure(
                attributedText: attr,
                width: width,
                typography: typography,
                theme: theme,
                selectedRange: localSel)

        case (let view as EditFoldRowView, .editFold(let mark)):
            return view.configure(mark: mark, width: width, theme: theme) { [weak self] in self?.toggleEditFold() }

        case (let view as NarrationRowView, .narration(let note)):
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
                    self?.toggleLine(id: item.id)
                })

        default:
            return 0
        }
    }

    func eventIsExpanded(_ item: TranscriptItem) -> Bool {
        guard let card = item.eventCard else { return false }
        return card.expanded != folding.isEventToggled(item.id)
    }

    func toggleEvent(id: String) {
        guard let index = itemIndexByID[id], let card = items[index].eventCard else { return }
        if card.expanded == folding.isEventToggled(id) { unpinFromBottom() }
        folding.toggleEvent(id)
        shrinkHolds.readerResized(id)
        appliedStates.removeValue(forKey: id)
        if card.source == "event_group" {
            syncProjectedItems(revealNewIDs: [], foldSnapshot: nil, animateShift: true, isUserToggle: true)
        } else {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// Open or close a folded note, a thought, or the line titled steps are merged into.
    private func toggleLine(id: String) {
        guard let index = itemIndexByID[id], items.indices.contains(index) else { return }
        switch items[index].payload {
        case .narration(let note):
            if !note.isExpanded, (mountedViews[id] as? NarrationRowView)?.isExpandable == false { return }
            if !note.isExpanded { unpinFromBottom() }
            note.isExpanded ? folding.closeNote(id) : folding.openNote(id)
        case .thinking(let thinking):
            guard let steps = thinking.steps else { return toggleThought(id: id) }
            shrinkHolds.readerResized(id)
            if !steps.isExpanded { unpinFromBottom() }
            steps.isExpanded ? folding.closeGroup(id) : folding.openGroup(id)
        default: return
        }
        // The line keeps its ID across states, so it anchors the viewport while the rows it
        // stands for mount or unmount below it.
        syncProjectedItems(
            revealNewIDs: [], foldSnapshot: nil, animateShift: true, isUserToggle: true,
            // Opened steps part the calls into groups of their own; open ones stay open.
            inheritSplitWorkGroupOpenState: folding.isGroupOpen(id))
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
              case .toolGroup(let payload) = items[index].payload, !payload.isBareHeading
        else { return }
        shrinkHolds.readerResized(id)
        let willExpand = !payload.isExpanded
        let collapseSnapshot: FoldSnapshot?
        if willExpand {
            collapseSnapshot = nil
            clearActiveFoldGhostLayers()
            unpinFromBottom()
            folding.openGroup(id)
            // Any held-open settled rows that will join this expanded group visibly at
            // `depth > 0` no longer wait to fold; items that would vanish into a collapsed
            // inner group (or belong to another group) keep their hold.
            for rawItemID in cardHolds.heldIDs {
                guard let rawIdx = rawItemIndexByID[rawItemID],
                      folding.groupShowingRow(at: rawIdx, in: foldContext) == id
                else { continue }
                cardHolds.release(rawItemID)
            }
        } else {
            // A freshly settled call can already be visible inside an auto-opened group.
            // Don't eject it back below the group when the reader closes it mid-hold.
            for entry in payload.entries where cardHolds.isHeld(entry.id) && !entry.isRunning {
                cardHolds.release(entry.id)
            }
            var childIDs: [String] = []
            let parentDepth = items[index].depth
            var scan = index + 1
            while scan < items.count && items[scan].depth > parentDepth {
                let child = items[scan]
                if !ToolGrouper.isActive(child) && !cardHolds.isHeld(child.id) {
                    childIDs.append(child.id)
                }
                scan += 1
            }
            collapseSnapshot = captureCollapseSnapshot(forGroupID: id, childIDs: childIDs)
            folding.closeGroup(id)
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

    func toggleToolExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .tool(let call, let isExpanded) = items[index].payload
        else { return }
        shrinkHolds.readerResized(id)
        // Keep sticky-bottom pinned when expanding a live running command so streaming
        // output stays in view; unpin for historical settled cards.
        if !isExpanded && !call.isRunning {
            unpinFromBottom()
        }
        if isExpanded {
            fullCommandIDs.remove(id)
        }
        find.contentWillChange()
        removeAttributedCache(for: id)
        var rawHasNestedChildren = false
        if let rawIdx = rawItemIndexByID[id], rawItems.indices.contains(rawIdx) {
            let parentDepth = rawItems[rawIdx].depth
            rawHasNestedChildren = (rawIdx + 1) < rawItems.count && rawItems[rawIdx + 1].depth > parentDepth
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = TranscriptItem(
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
            items[index] = TranscriptItem(
                id: id,
                payload: .tool(call, isExpanded: !isExpanded),
                spacingAfter: items[index].spacingAfter,
                revision: items[index].revision &+ 1,
                depth: items[index].depth)
            syncStackedToolSpacing(around: index)
            find.contentDidChange()
            mountViews(in: pcodeClipViewportRect)
            updatedIndex = index
        }
        if !isExpanded, call.isRunning, call.isBackgroundJob {
            followOpenJobs()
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
                let targetY = max(-scrollView.contentInsets.top, entry.yOffset - scrollView.contentInsets.top - 12)
                moveClip(to: CGPoint(x: 0, y: targetY), in: scrollView)
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }

    private func toggleDiffExpansion(id: String) {
        guard let index = itemIndexByID[id],
              items.indices.contains(index),
              case .diff(let payload, let isExpanded) = items[index].payload
        else { return }
        shrinkHolds.readerResized(id)
        folding.readerToggledDiff(id)
        if !isExpanded {
            unpinFromBottom()
        }
        find.contentWillChange()
        removeAttributedCache(for: id)
        if let rawIdx = rawItemIndexByID[id], rawItems.indices.contains(rawIdx) {
            noteRawItemsMutation(from: rawIdx)
            rawItems[rawIdx] = TranscriptItem(
                id: id,
                payload: .diff(payload, isExpanded: !isExpanded),
                spacingAfter: rawItems[rawIdx].spacingAfter,
                revision: rawItems[rawIdx].revision &+ 1,
                depth: rawItems[rawIdx].depth)
        }
        items[index] = TranscriptItem(
            id: id,
            payload: .diff(payload, isExpanded: !isExpanded),
            spacingAfter: items[index].spacingAfter,
            revision: items[index].revision &+ 1,
            depth: items[index].depth)
        syncStackedToolSpacing(around: index)
        find.contentDidChange()
        mountViews(in: pcodeClipViewportRect)
        // If collapsing a long diff card from its bottom button, unpin and keep its top visible.
        if isExpanded, let scrollView = enclosingScrollView, layoutEngine.entries.indices.contains(index) {
            let entry = layoutEngine.entries[index]
            let vis = scrollView.documentVisibleRect
            if entry.yOffset < vis.minY {
                finishWidthSettling()
                unpinFromBottom()
                let targetY = max(-scrollView.contentInsets.top, entry.yOffset - scrollView.contentInsets.top - 12)
                moveClip(to: CGPoint(x: 0, y: targetY), in: scrollView)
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

    private func dequeueRowView(for kind: TranscriptItem.Kind) -> any TranscriptRowHosting {
        if var pool = reusePools[kind], let recycled = pool.popLast() {
            reusePools[kind] = pool
            Self.removeRevealFlashLayers(from: recycled)
            return recycled
        }
        switch kind {
        case .prompt: return PromptRowView()
        case .prose: return ProseRowView()
        case .codeBlock: return CodeBlockView()
        case .figure: return FigureRowView()
        case .table: return TableBlockView()
        case .tool: return ToolCardView()
        case .toolGroup: return ToolGroupCardView()
        case .diff: return DiffCardView()
        case .thinking: return ThinkingCardView()
        case .note: return NoteRowView()
        case .status: return StatusRowView()
        case .continuation, .fork: return ContinuationRowView(kind: kind)
        case .answerActions: return AnswerActionsRowView()
        case .editFold: return EditFoldRowView()
        case .narration: return NarrationRowView()
        }
    }

    /// Spare row views kept per kind. A scroll pass recycles the rows leaving before it mounts
    /// the ones arriving, and a wholesale replace remounts about a viewport's worth, so a few
    /// dozen covers reuse; past that each spare is just TextKit storage and a layer nobody needs.
    static let reusePoolLimitPerKind = 24

    /// Take `view` off screen and keep it for reuse, unless its kind already has enough spares.
    private func recycle(_ view: any TranscriptRowHosting) {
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
    /// `following` says where the origin goes. With `allowSmoothGlide`, a view pinned to the
    /// bottom on screen glides there over the next display link ticks.
    /// `pinnedShiftAbove` is how much of the height change came from rows wholly above the
    /// viewport (`ScrollFollowing.Change.shiftAbove`).
    func applyDocumentHeight(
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
        let viewport = TranscriptViewport(scrollView)
        let oldHeight = frame.size.height
        let placement = following.place(
            .init(
                contentHeight: newHeight, documentHeight: oldHeight, viewport: viewport,
                pins: pinIfNeeded, originDelta: scrollOriginDelta, shiftAbove: pinnedShiftAbove,
                mayGlide: allowSmoothGlide && window != nil, isLive: followsLiveOutput, scale: pixelScale),
            latestAnswer: { latestAnswer(in: scrollView) })
        if placement.extendsGlide { ensureDisplayLinkRunning() }
        if placement.touchesGlide { reportGlide() }
        let targetHeight = placement.documentHeight

        let wasApplyingDocumentHeight = isApplyingDocumentHeight
        isApplyingDocumentHeight = true
        defer {
            isApplyingDocumentHeight = wasApplyingDocumentHeight
            lastClipOriginY = clipView.bounds.origin.y
            // A fold or collapse can bring a scrolled-up reader back near the bottom.
            refreshJumpToBottomVisibility()
            (scrollView as? TranscriptScrollView)?.marks.refresh()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if targetHeight >= oldHeight {
            frame.size = CGSize(width: clipView.bounds.width, height: targetHeight)
            let clamped = clipView.constrainBoundsRect(
                CGRect(origin: CGPoint(x: clipView.bounds.origin.x, y: placement.originY), size: clipView.bounds.size))
            if abs(clamped.origin.y - clipView.bounds.origin.y) > 0.25 {
                clipView.scroll(to: clamped.origin)
                scrollView.reflectScrolledClipView(clipView)
            }
        } else {
            let clampedY = min(
                max(-viewport.topInset, placement.originY), viewport.bottomOriginY(documentHeight: targetHeight))
            if abs(clampedY - clipView.bounds.origin.y) > 0.25 {
                clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: clampedY))
                scrollView.reflectScrolledClipView(clipView)
            }
            frame.size = CGSize(width: clipView.bounds.width, height: targetHeight)
        }
        CATransaction.commit()
        // Unpin at the answer first, so the phase is placed for the state it ends in.
        if let heldAnswer = placement.heldAnswerID { holdAtAnswer(heldAnswer) }
        positionResultFooter()
    }

    private func distanceFromBottom(in scrollView: NSScrollView) -> CGFloat {
        TranscriptViewport(scrollView).distanceFromBottom(documentHeight: frame.size.height)
    }

    private var pixelScale: CGFloat { max(window?.backingScaleFactor ?? 2.0, 1.0) }

    /// Distance from the real content bottom (`layoutEngine.totalHeight`), excluding temporary
    /// slack left behind by a post-fold shrink so empty slack never triggers
    /// unread / "Jump to bottom" state.
    func contentDistanceFromBottom(in scrollView: NSScrollView) -> CGFloat {
        let viewport = TranscriptViewport(scrollView)
        return viewport.distanceFromBottom(documentHeight: max(layoutEngine.totalHeight, viewport.unobstructedHeight))
    }

    // MARK: - DisplayLink Coalesced Streaming

    private func ensureDisplayLinkRunning() {
        guard displayLink == nil, window != nil else { return }
        lastDisplayLinkTargetTimestamp = nil
        let proxy = DisplayLinkProxy(target: self)
        let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = Self.displayLinkFrameRate(for: windowActivity, glanced: isGlanced)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Full ProMotion rate for the window being looked at; a background window still
    /// streams smoothly at 60 Hz, and a hidden one only needs to keep the reveal moving.
    static func displayLinkFrameRate(for state: WindowActivityState, glanced: Bool = false) -> CAFrameRateRange {
        switch glanced ? .hidden : state {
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
        guard reveals.isActive, displayLink == nil, window != nil, isPaneActive else { return }
        if !followsLiveOutput {
            completeAllReveals()
            return
        }
        if reveals.hasRow(in: revealWindow, span: { rowSpan($0) }) {
            ensureDisplayLinkRunning()
        }
    }

    /// The part of the document the reader can actually see, down to the clip bottom minus
    /// `contentInsets.bottom`, because rows scroll on under the composer
    /// dock (and any steering bubbles). Gating reveals on the raw clip bottom swept new rows
    /// while they sat hidden under the dock, so they then glided up already drawn.
    private var revealWindow: TranscriptReveals.Window {
        let viewport = pcodeClipViewportRect
        guard let scrollView = enclosingScrollView else { return .init(top: viewport.minY, bottom: viewport.maxY) }
        let clipView = scrollView.contentView
        let bottom = convert(clipView.bounds, from: clipView).maxY - scrollView.contentInsets.bottom
        return .init(top: viewport.minY, bottom: bottom)
    }

    /// How far `entry` may reveal while part of its row is still below `visibleMaxY`, in the
    /// entry's progress units; `nil` once the whole row is in view (or it isn't mounted).
    /// Runs every frame for the head entry, so it must stay cheap: a coordinate conversion and
    /// a binary search over the text view's cached line tops.
    private func revealProgressCap(for entry: RevealQueue.Entry, visibleMaxY: CGFloat) -> CGFloat? {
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
            let feather = CurtainEdge.featherFraction(rowHeight: frame.height)
            return entry.targetExtent * max(0, visible) / (frame.height * (1 + feather))
        }
    }

    var isDisplayLinkRunningForTesting: Bool { displayLink != nil }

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
        if following.isGliding {
            if following.followsBottom, let scrollView = enclosingScrollView {
                let clipView = scrollView.contentView
                let (desiredY, heldAnswer) = following.step(
                    by: dt, speed: reveals.speedMultiplier, documentHeight: frame.size.height,
                    viewport: .init(scrollView), scale: pixelScale, latestAnswer: { latestAnswer(in: scrollView) })
                defer {
                    if let heldAnswer {
                        holdAtAnswer(heldAnswer)
                        positionResultFooter()
                    }
                }
                let clamped = clipView.constrainBoundsRect(
                    CGRect(origin: CGPoint(x: clipView.bounds.origin.x, y: desiredY), size: clipView.bounds.size))
                if abs(clamped.origin.y - clipView.bounds.origin.y) >= (0.5 / pixelScale) {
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
                    // Only remount when the visible item range actually changed.
                    let newVisible = layoutEngine.visibleRange(in: mountingRect(including: pcodeClipViewportRect))
                    if newVisible != lastMountedRange {
                        mountViews(in: pcodeClipViewportRect)
                    }
                }
            } else {
                following.stopGliding()
            }
        }
        if liveHeadingLag > 0 { updateLiveHeading() }
        reportGlide()

        // 2. Step the visibility-gated visual reveal queue (ink-sweep / curtain).
        let window = revealWindow
        let frame = reveals.advance(
            by: dt, in: window, span: { rowSpan($0) },
            cap: { revealProgressCap(for: $0, visibleMaxY: window.bottom) })
        clearReveals(frame.passed)
        for update in frame.updates {
            guard let rowView = mountedViews[update.itemID] else { continue }
            switch update.style {
            case .inkSweep:
                applyRevealLook(to: rowView.primaryTextView)
                rowView.primaryTextView?.inkSweepFrontier = update.frontier
            case .curtain:
                rowView.setCurtainRevealProgress(
                    update.curtainProgress, effect: reveals.look.blockEffect, params: reveals.look.params)
            }
        }

        // Pause the display link when idle OR when scrolled up with only offscreen reveals queued
        // (avoids spinning at 120Hz while scrolled up; resumes on scroll/Jump to bottom).
        if !following.isGliding && (!reveals.isActive || !frame.madeProgress) {
            if reveals.isActive {
                let rest = reveals.rest(
                    in: window, span: { rowSpan($0) },
                    cap: { revealProgressCap(for: $0, visibleMaxY: window.bottom) })
                clearReveals(rest.finished)
                if !rest.stalled.isEmpty { logStalledReveals(rest.stalled, visibleMaxY: window.bottom) }
                // What is left is out of sight. Once the turn is over it must not wait there
                // to sweep in when the reader scrolls to it.
                if !followsLiveOutput { completeAllReveals() }
            }
            stopDisplayLink()
        }
    }

    private func logStalledReveals(_ stalled: [TranscriptReveals.Entry], visibleMaxY: CGFloat) {
        let details = stalled.map { entry in
            let kind = itemIndexByID[entry.itemID].map { "\(items[$0].kind)" } ?? "missing"
            let top = rowSpan(entry.itemID).map { String(format: "%.1f", $0.top) } ?? "nil"
            return "\(entry.itemID)(\(kind), \(entry.style), "
                + "\(String(format: "%.1f/%.1f", entry.progress, entry.targetExtent)), y=\(top))"
        }
        NSLog(
            "PCodeTranscript: reveal stalled on display-link pause "
            + "(visMaxY=%.1f, sticky=%@, remaining=%ld); force-completed: %@",
            visibleMaxY,
            "\(following.mode)",
            reveals.pendingCount,
            details.joined(separator: ", "))
    }

    private func stopGliding() {
        following.stopGliding()
        reportGlide()
    }

    private func reportGlide() {
        if let active = following.glideChange() { onSmoothGlideActiveChanged?(active) }
    }

    // MARK: - Model-Owned Cross-Item Selection & Copy

    override func pressureChange(with event: NSEvent) {
        if event.stage == 2 && !textSelection.pressOpenedPreview { quickLook(with: event) }
        else { super.pressureChange(with: event) }
    }

    private func previewURL(at point: CGPoint) -> URL? {
        if let link = linkURL(at: point) { return link }
        guard let index = layoutEngine.itemIndex(atY: point.y), items.indices.contains(index),
              case .diff(let diff, _) = items[index].payload,
              let row = mountedViews[items[index].id], row.frame.contains(point),
              point.y - row.frame.minY < DiffCardView.headerHeight,
              let marker = PathLink.markerURL(forPathText: diff.path) else { return nil }
        return PathLink.resolvedLinkURL(marker, in: self)
    }

    override func quickLook(with event: NSEvent) {
        guard !textSelection.pressOpenedPreview else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let url = previewURL(at: point), WorkspacePreview.quickLook(url, from: self) {
            textSelection.previewOpened()
        } else {
            super.quickLook(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        rowPeek.cancel()
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Let standard copy/select-all/find shortcuts or Escape (or `q` in the /btw drawer) clear
        // selection; forward ordinary typing back to the docked composer so focus never feels stranded.
        if event.keyCode == 53 || (swallowsQToReturnFocus && mods.isEmpty && event.charactersIgnoringModifiers == "q") {
            textSelection.select(nil)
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
            return textSelection.hasSelectedText
        }
        if item.action == #selector(selectAll(_:)) {
            return !items.isEmpty
        }
        if let valid = validateFindMenuItem(item) {
            return valid
        }
        return false
    }

    /// Scroll the item at `index` (and optionally `localRange` within it) into the unobstructed
    /// viewport (excluding both content insets), unpinning sticky-bottom and mounting views.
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
        // What was found may be past the preview's end.
        if localRange != nil, thoughtLook(of: items[index]) == .folded { toggleThought(id: items[index].id) }

        let scrollToY: (CGFloat) -> Void = { targetY in
            let viewport = TranscriptViewport(scrollView)
            let maxOriginY = viewport.bottomOriginY(documentHeight: self.frame.size.height)
            let originY = min(max(-viewport.topInset, targetY - viewport.topInset), maxOriginY)
            self.moveClip(to: CGPoint(x: 0, y: originY), in: scrollView)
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
            if !openThreadLine(items[idx]) { toggleEvent(id: id) }
        case .tool:
            pressToolRow(id: id)
        case .toolGroup:
            toggleToolGroupExpansion(id: id)
        case .diff:
            toggleDiffExpansion(id: id)
        case .narration, .thinking:
            toggleLine(id: id)
        case .editFold:
            toggleEditFold()
        case .answerActions(let copyMarkdown):
            guard !copyMarkdown.isEmpty else { return }
            textSelection.copy(copyMarkdown)
            if let actionRow = mountedViews[id] as? AnswerActionsRowView {
                actionRow.copyButton.flashCopied()
            }
        default:
            break
        }
    }

    /// Plain-text string for the current selection (used by `copy(_:)` and unit tests).
    func selectedPlainText() -> String {
        guard let selection = textSelection.selection, !selection.isEmpty else { return "" }
        return TranscriptCopyText.text(
            of: selection,
            in: items,
            textForItem: { plainTextForCopy(at: $0) },
            wholeNoteText: { id, note in
                TranscriptCopyText.wholeText(
                    of: note,
                    parts: rawItems.lazy.filter { self.narrationIDByRawItemID[$0.id] == id },
                    typography: typography,
                    theme: theme)
            })
    }

    @objc func copy(_ sender: Any?) {
        let copied = selectedPlainText()
        guard !copied.isEmpty else { return }
        textSelection.copy(copied)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        var click = TranscriptMenus.Click()
        click.canAskAboutSelection = onAskAbout != nil && selectedQuote() != nil
        if let url = linkURL(at: point), TranscriptMenus.hasLinkItems(url) { click.link = url }
        click.toolGroup = mountedViews.values.compactMap({ $0 as? ToolGroupCardView })
            .first(where: { $0.hasInspectAction && $0.frame.contains(point) })
        click.quote = quoteCopyText(at: point)
        if let index = rowIndex(under: point), items[index].hasWorkerPrompt,
           case .prompt(_, let text, _) = items[index].payload, let newline = text.firstIndex(of: "\n") {
            click.workerMessage = String(text[text.index(after: newline)...])
        } else if let index = rowIndex(under: point), case .tool(let call, _) = items[index].payload,
                  let report = call.workerPrompt, report.source == "worker" {
            click.workerMessage = String(report.body)
        }
        if let index = rowIndex(under: point), case .table(let table) = items[index].payload { click.table = table }
        click.answerMarkdown = answerMarkdown(at: point)
        click.turn = rowIndex(under: point).flatMap { TranscriptRowTurn.owning(itemAt: $0, in: items) }
        return menus.contextMenu(for: click, textResponder: self)
    }

    /// The row at `docPoint`. `itemIndex(atY:)` clamps to the nearest row; the point must be on it.
    func rowIndex(under docPoint: CGPoint) -> Int? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx),
              layoutEngine.entries.indices.contains(idx),
              docPoint.y >= layoutEngine.entries[idx].yOffset,
              docPoint.y <= layoutEngine.entries[idx].yOffset + layoutEngine.entries[idx].height
        else { return nil }
        return idx
    }

    /// The stripped, soft-unwrapped text of the quotable blockquote at `docPoint`, if any.
    func quoteCopyText(at docPoint: CGPoint) -> String? {
        rowIndex(under: docPoint).flatMap { TranscriptCopyText.quote(at: $0, in: items) }
    }

    /// The Markdown source of the answer whose prose or footer is at `docPoint`, if any.
    func answerMarkdown(at docPoint: CGPoint) -> String? {
        rowIndex(under: docPoint).flatMap { TranscriptCopyText.answerMarkdown(of: items[$0]) }
    }

    override func selectAll(_ sender: Any?) {
        textSelection.selectAll(rowCount: items.count, textLength: copyTextLength(at:))
    }

    /// UTF-16 length of the row's `plainTextForCopy`.
    func copyTextLength(at index: Int) -> Int {
        (plainTextForCopy(at: index) as NSString).length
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
            // As shown, so what is selected is what is copied.
            return table.sorted(by: tableSorts[item.id]).plainText
        case .tool(let call, let isExpanded):
            return cachedToolAttributedString(for: item.id, call: call, isExpanded: isExpanded).string
        case .toolGroup(let payload):
            return cachedToolGroupAttributedString(for: item.id, payload: payload).string
        case .diff(let payload, let isExpanded):
            return isExpanded
                ? cachedDiffAttributedString(for: item.id, payload: payload).string
                : DiffCardView.summaryLine(for: payload)
        case .thinking(let thinking):
            return ThinkingCardView.plainText(of: cachedThinkingAttributedString(for: item.id, thinking: thinking))
        case .note(let text, let tone):
            return cachedNoteAttributedString(for: item.id, text: text, tone: tone).string
        case .status(let status):
            return cachedStatusAttributedString(for: item.id, status: status).string
        case .continuation(let kind):
            return kind.label
        case .fork(let mark):
            return mark.label
        case .editFold, .answerActions:
            return ""
        case .narration(let note):
            return cachedNarrationAttributedString(for: item.id, payload: note).string
        }
    }

    func selectionPosition(at docPoint: CGPoint) -> TranscriptSelection.Position? {
        guard let idx = layoutEngine.itemIndex(atY: docPoint.y),
              items.indices.contains(idx)
        else { return nil }
        let id = items[idx].id
        if let rowView = mountedViews[id],
           let offset = rowView.selectionOffset(at: rowView.convert(docPoint, from: self))
        {
            return TranscriptSelection.Position(itemIndex: idx, utf16Offset: offset)
        }
        let entry = layoutEngine.entries[idx]
        let len = copyTextLength(at: idx)
        let offset = docPoint.y < entry.yOffset + entry.height * 0.5 ? 0 : len
        return TranscriptSelection.Position(itemIndex: idx, utf16Offset: offset)
    }

    func magnifiedBlock(at point: CGPoint) -> NSAttributedString? {
        guard let index = layoutEngine.itemIndex(atY: point.y), items.indices.contains(index),
              let row = mountedViews[items[index].id], row.frame.contains(point) else { return nil }
        switch items[index].payload {
        case .codeBlock(let language, _, let code, _, _, _):
            // Rows are chunked; any chunk should show the complete fence.
            let font = typography.codeNSFont(scale: typography.codeBlockScale)
            if let tokens = highlighter.cachedTokens(code: code, language: language) {
                return PrismSyntaxHighlighter.attributedString(
                    from: tokens, font: font,
                    palette: .make(background: theme.codeBackground, foreground: theme.foreground),
                    lineHeight: typography.lineHeight(scale: typography.codeBlockScale))
            }
            return NSAttributedString(string: code, attributes: [.font: font, .foregroundColor: theme.foreground])
        case .diff(let payload, _):
            return DiffCardView.attributedPatch(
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

    private func updateMountedSelectionHighlights() {
        for (id, rowView) in mountedViews {
            guard let idx = itemIndexByID[id] else { continue }
            let len = rowView.selectableTextLength
            rowView.setSelectedRange(textSelection.selection?.localRange(forItem: idx, utf16Length: len))
        }
        if textSelection.selection == nil {
            scheduleSectionFoldCheck()
        }
    }

    // MARK: - Row Text Caches

    func removeAttributedCache(for id: String) {
        naturalWidthCache.removeValue(forKey: id)
        toolTrailingMetaCache.removeValue(forKey: id)
        attributedCache.remove(for: id)
    }

    private func clearAttributedCache() {
        attributedCache.removeAll(keepingCapacity: true)
        naturalWidthCache.removeAll(keepingCapacity: true)
        toolTrailingMetaCache.removeAll(keepingCapacity: true)
    }

    /// Kept off screen for later (`ParkedTranscripts`): let go of what a few parked
    /// transcripts would otherwise each hold, namely the mounted row views (TextKit layouts and
    /// layer backing stores), the spare and measuring views, and the parsed text of every row
    /// not on screen. Layout heights, items and the scroll origin stay, so joining a window
    /// again remounts the same rows at the same place (`viewDidMoveToWindow`), re-parsing
    /// nothing at the same width since the rows that were on screen keep their parsed text.
    func releaseCachesForParking() {
        attributedCache.removeAll(except: Set(mountedViews.keys))
        naturalWidthCache.removeAll(keepingCapacity: false)
        toolTrailingMetaCache.removeAll(keepingCapacity: false)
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

    /// `ToolCardView.trailingMetaText`, memoized per item revision.
    private func cachedToolTrailingMeta(for item: TranscriptItem, call: PeekToolCall, isExpanded: Bool) -> String? {
        if let cached = toolTrailingMetaCache[item.id], cached.revision == item.revision, cached.isExpanded == isExpanded {
            return cached.meta
        }
        let meta = ToolCardView.trailingMetaText(for: call, isExpanded: isExpanded)
        toolTrailingMetaCache[item.id] = (item.revision, isExpanded, meta)
        return meta
    }

    /// Reads the view's own width, look and row state for estimating unmeasured heights.
    var heightEstimator: TranscriptHeightEstimator {
        TranscriptHeightEstimator(
            width: bounds.width,
            typography: typography,
            toggledEventIDs: folding.toggledEventIDs,
            siblingInfoByTurnID: menus.treeSnapshot.siblingInfoByTurnID,
            thoughtLook: thoughtLook)
    }

    func cachedProseAttributedString(
        for id: String,
        markdown: String,
        referenceDefinitions: String,
        indent: MarkdownIndent
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = TranscriptMarkdown.attributedString(
            forProse: markdown,
            referenceDefinitions: referenceDefinitions,
            indent: indent,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedToolAttributedString(
        for id: String,
        call: PeekToolCall,
        isExpanded: Bool
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = ToolCardView.attributedText(
            for: call,
            isExpanded: isExpanded,
            showsAll: fullCommandIDs.contains(id),
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedToolGroupAttributedString(
        for id: String,
        payload: ToolGroupPayload
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = ToolGroupCardView.attributedText(
            for: payload,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedNoteAttributedString(
        for id: String,
        text: String,
        tone: NoteTone
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = NoteRowView.attributedText(
            for: text,
            tone: tone,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedStatusAttributedString(
        for id: String,
        status: PeekTurn.Status
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = StatusRowView.attributedText(
            for: status,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedContinuationAttributedString(
        for id: String,
        kind: ContinuationKind
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = ContinuationRowView.attributedText(
            for: kind,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedForkAttributedString(for id: String, mark: ForkOrigin) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = ContinuationRowView.attributedText(for: mark, typography: typography, theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedDiffAttributedString(
        for id: String,
        payload: DiffPayload
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = DiffCardView.attributedPatch(
            for: payload,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedThinkingAttributedString(
        for id: String,
        thinking: ThinkingPayload
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let isFolded = itemIndexByID[id].map { thoughtLook(of: items[$0]) == .folded } ?? false
        let built = ThinkingCardView.attributedText(
            for: thinking,
            isFolded: isFolded,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }

    private func cachedNarrationAttributedString(
        for id: String,
        payload: NarrationPayload
    ) -> NSAttributedString {
        if let cached = attributedCache.value(for: id) {
            return cached
        }
        let built = NarrationRowView.attributedText(
            for: payload,
            typography: typography,
            theme: theme)
        attributedCache.store(built, for: id)
        return built
    }
}
