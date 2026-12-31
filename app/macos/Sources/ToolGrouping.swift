import AppKit
import Combine
import Foundation

/// What the reader sees of the model's thinking: `show_thinking` and, where it shows,
/// `TranscriptPreferences.foldThoughts`. Raw values are `/show-thinking`'s arguments.
enum ThinkingDisplay: String, CaseIterable {
    case shown = "on"
    case autoCollapsed = "auto"
    case hidden = "off"

    init(shown: Bool, folds: Bool) {
        self = !shown ? .hidden : folds ? .autoCollapsed : .shown
    }

    var title: String {
        switch self {
        case .shown: "Show"
        case .autoCollapsed: "Auto-collapse"
        case .hidden: "Hide"
        }
    }
}

/// pcode's `show_thinking` preference as Pcode.app's transcript reads it: `off` hides
/// thinking rows, and any other mode (`scrollback`, or the terminal-only `activity-panel`)
/// shows them. A live session's host reports its own mode; this covers everything else.
enum ThinkingVisibility {
    private static let lock = NSLock()
    /// Last known visibility per running `hostID` (fallback for hosts started before
    /// `HostEntry.show_thinking` existed, so switching back never flashes).
    private static var rememberedByHostID: [String: Bool] = [:]

    static func isShown(mode: String) -> Bool { mode != "off" }

    static func isShown(optionalMode: String?) -> Bool? {
        guard let mode = optionalMode, !mode.isEmpty else { return nil }
        return isShown(mode: mode)
    }

    static func remember(_ shown: Bool, forHostID hostID: String?) {
        guard let hostID, !hostID.isEmpty else { return }
        lock.lock()
        rememberedByHostID[hostID] = shown
        lock.unlock()
    }

    static func rememberedVisibility(forHostID hostID: String?) -> Bool? {
        guard let hostID, !hostID.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return rememberedByHostID[hostID]
    }

    /// Pick the initial visibility before drawing a session's disk journal:
    /// 1. The running host's `HostEntry.show_thinking` (authoritative on-disk state).
    /// 2. Live RPC `thinkingMode` from an attached composer session (covers older hosts).
    /// 3. Remembered visibility for this `hostID` from a prior welcome/toggle (older hosts).
    /// 4. Global `preferences.json` default (stopped/new sessions, which boot with it).
    static func resolveInitialVisibility(
        hostEntryMode: String?,
        composerMode: String?,
        rememberedHostVisibility: Bool?,
        defaultVisibility: () -> Bool = loadDefaultFromPreferences
    ) -> Bool {
        if let shown = isShown(optionalMode: hostEntryMode) { return shown }
        if let shown = isShown(optionalMode: composerMode) { return shown }
        if let rememberedHostVisibility { return rememberedHostVisibility }
        return defaultVisibility()
    }

    static func initialVisibility(
        sessionID: String?,
        hostID: String?,
        composerMode: String? = nil,
        in directory: URL = SessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) },
        defaultVisibility: () -> Bool = loadDefaultFromPreferences
    ) -> Bool {
        let target = SessionInfo.liveHostTarget(
            forSessionID: sessionID,
            hostID: hostID,
            in: directory,
            isAlive: isAlive)
        let resolvedHostID = target?.hostID ?? hostID
        return resolveInitialVisibility(
            hostEntryMode: target?.showThinking,
            composerMode: composerMode,
            rememberedHostVisibility: rememberedVisibility(forHostID: resolvedHostID),
            defaultVisibility: defaultVisibility)
    }

    static func loadDefaultFromPreferences() -> Bool {
        let url = Preferences.url()
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = json["show_thinking"] as? String
        else { return true }
        return isShown(mode: mode)
    }
}

enum AutoExpand: String, CaseIterable, Sendable {
    case edits, search, reads, shells

    var title: String {
        switch self {
        case .edits: return "Edits and writes"
        case .search: return "Searches and file listings"
        case .reads: return "File reads"
        case .shells: return "Shell commands"
        }
    }

    /// Nothing opens by itself until the user picks a category: edits fold like other calls.
    static func load(_ defaults: UserDefaults = .standard) -> Set<Self> {
        guard let saved = defaults.stringArray(forKey: key) else { return [] }
        return Set(saved.compactMap(Self.init(rawValue:)))
    }

    static let key = "PCodeTranscriptAutoExpand"

    static func category(_ name: String) -> Self? {
        switch ToolGrouper.categoryNames(for: name).key {
        case "edit", "write": return .edits
        case "search", "find", "list", "web_search", "result_search": return .search
        case "read": return .reads
        case "shell": return .shells
        default: return nil
        }
    }
}

/// Manual choices take precedence over the defaults, including across live reprojections.
struct GroupExpansion {
    var automatic: Set<AutoExpand> = []
    var collapsed: Set<String> = []

    func matches(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .diff: return automatic.contains(.edits)
        case .tool(let call, _): return matches(call.name)
        case .toolGroup(let group): return group.entries.contains { matches($0.toolName) }
        default: return false
        }
    }

    func matches(_ name: String) -> Bool {
        AutoExpand.category(name).map(automatic.contains) ?? false
    }

    func opens(_ id: String, when matches: @autoclosure () -> Bool) -> Bool {
        !automatic.isEmpty && !collapsed.contains(id) && matches()
    }
}

/// App-owned transcript presentation preferences (persisted in `UserDefaults`).
final class TranscriptPreferences: ObservableObject {
    static let shared = TranscriptPreferences()

    private enum Keys {
        static let groupTools = "PCodeTranscriptGroupTools"
        /// Opt-in since Activity became the view for watching work (`dev/session-display.md`).
        static let dimNotes = "PCodeTranscriptDimNotes"
        /// The same switch from when it defaulted to on. Its stored value is dropped rather
        /// than migrated: `true` there cannot be told apart from never having chosen.
        static let legacyDemoteNotes = "PCodeTranscriptDemoteNotes"
        static let foldFinishedWork = "PCodeTranscriptFoldFinishedWork"
        static let foldSections = "PCodeTranscriptFoldSections"
        static let foldThoughts = "PCodeTranscriptFoldThoughts"
        static let foldSummaryFade = "PCodeTranscriptFoldSummaryFade"
        static let promptStyle = "PCodeTranscriptPromptStyle"
        static let revealBlurRise = "PCodeTranscriptRevealBlurRise"
        static let revealEdgeTint = "PCodeTranscriptRevealEdgeTint"
        static let revealEffectOnBlocks = "PCodeTranscriptRevealEffectOnBlocks"
        static let revealBand = "PCodeTranscriptRevealBand"
        static let revealBlur = "PCodeTranscriptRevealBlur"
        static let revealRise = "PCodeTranscriptRevealRise"
        static let revealTint = "PCodeTranscriptRevealTint"
    }

    private let defaults: UserDefaults

    @Published var autoExpand: Set<AutoExpand> {
        didSet { defaults.set(autoExpand.map(\.rawValue).sorted(), forKey: AutoExpand.key) }
    }

    /// When `true` (default), consecutive settled tool/edit calls fold into a single
    /// expandable summary pill above any currently running tools.
    @Published var groupTools: Bool {
        didSet {
            guard groupTools != oldValue else { return }
            defaults.set(groupTools, forKey: Keys.groupTools)
        }
    }

    /// When `true` (default off), an assistant message followed by a tool call in the same turn
    /// shows dimmed and clamped to two lines, expandable in place; the turn's answer is untouched.
    /// Off, progress notes read at full size, which is what Activity is for.
    @Published var demoteNotes: Bool {
        didSet {
            guard demoteNotes != oldValue else { return }
            defaults.set(demoteNotes, forKey: Keys.dimNotes)
        }
    }

    /// When `true` (default), a finished turn's work folds into one "Worked for ..." row
    /// between the prompt and the answer (`foldingFinishedTurns`).
    @Published var foldFinishedWork: Bool {
        didSet {
            guard foldFinishedWork != oldValue else { return }
            defaults.set(foldFinishedWork, forKey: Keys.foldFinishedWork)
        }
    }

    /// When `true` (default), a running turn's earlier sections fold into their headlines as
    /// it moves on (`foldingWorkSections`). Only takes effect with `foldFinishedWork`.
    @Published var foldSections: Bool {
        didSet {
            guard foldSections != oldValue else { return }
            defaults.set(foldSections, forKey: Keys.foldSections)
        }
    }

    /// The stored `demoteNotes` choice, readable off the main thread (history is projected
    /// there before a transcript exists to ask).
    static func storedDemoteNotes(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Keys.dimNotes)
    }

    /// When `true` (default), a thought shrinks to two lines once the model moves on.
    @Published var foldThoughts: Bool {
        didSet {
            guard foldThoughts != oldValue else { return }
            defaults.set(foldThoughts, forKey: Keys.foldThoughts)
        }
    }

    /// When `true` (default off), a group's summary cross-fades to its new text as a tool
    /// folds into it, instead of changing in one frame.
    @Published var foldSummaryFade: Bool {
        didSet {
            guard foldSummaryFade != oldValue else { return }
            defaults.set(foldSummaryFade, forKey: Keys.foldSummaryFade)
        }
    }

    /// How submitted prompts are framed in the transcript.
    @Published var promptStyle: PromptStyle {
        didSet {
            guard promptStyle != oldValue else { return }
            defaults.set(promptStyle.rawValue, forKey: Keys.promptStyle)
        }
    }

    /// Streaming prose sharpens out of a blur and lifts into place at the reveal edge.
    @Published var revealBlurRise: Bool {
        didSet {
            guard revealBlurRise != oldValue else { return }
            defaults.set(revealBlurRise, forKey: Keys.revealBlurRise)
        }
    }

    /// Streaming prose carries an accent-coloured glow at the reveal edge.
    @Published var revealEdgeTint: Bool {
        didSet {
            guard revealEdgeTint != oldValue else { return }
            defaults.set(revealEdgeTint, forKey: Keys.revealEdgeTint)
        }
    }

    /// Diffs, code blocks and tool output (everything revealed by the curtain) get blur/tint too.
    @Published var revealEffectOnBlocks: Bool {
        didSet {
            guard revealEffectOnBlocks != oldValue else { return }
            defaults.set(revealEffectOnBlocks, forKey: Keys.revealEffectOnBlocks)
        }
    }

    /// Tunables for the reveal effects (edge width, blur, rise, tint strength), set from the
    /// Settings sliders. Only values that differ from the built-in defaults are stored, so
    /// changing a default in code reaches everyone who never moved that slider.
    @Published var revealParams: RevealEffectParams {
        didSet {
            guard revealParams != oldValue else { return }
            let base = RevealEffectParams()
            func store(_ value: CGFloat, _ fallback: CGFloat, _ key: String) {
                if abs(value - fallback) < 0.001 { defaults.removeObject(forKey: key) } else { defaults.set(Double(value), forKey: key) }
            }
            store(revealParams.featherWidth, base.featherWidth, Keys.revealBand)
            store(revealParams.blurRadius, base.blurRadius, Keys.revealBlur)
            store(revealParams.rise, base.rise, Keys.revealRise)
            store(revealParams.tintStrength, base.tintStrength, Keys.revealTint)
        }
    }

    /// The reveal effect the two toggles select (both on combine).
    var revealEffect: RevealEffect {
        RevealEffect.from(blurRise: revealBlurRise, edgeTint: revealEdgeTint)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoExpand = AutoExpand.load(defaults)
        self.foldSummaryFade = defaults.bool(forKey: Keys.foldSummaryFade)
        self.revealBlurRise = defaults.bool(forKey: Keys.revealBlurRise)
        self.revealEdgeTint = defaults.bool(forKey: Keys.revealEdgeTint)
        self.revealEffectOnBlocks = defaults.bool(forKey: Keys.revealEffectOnBlocks)
        var params = RevealEffectParams()
        func load(_ key: String) -> CGFloat? {
            (defaults.object(forKey: key) as? NSNumber).map { CGFloat($0.doubleValue) }
        }
        params.featherWidth = load(Keys.revealBand) ?? params.featherWidth
        params.blurRadius = load(Keys.revealBlur) ?? params.blurRadius
        params.rise = load(Keys.revealRise) ?? params.rise
        params.tintStrength = load(Keys.revealTint) ?? params.tintStrength
        self.revealParams = params
        if defaults.object(forKey: Keys.groupTools) == nil {
            self.groupTools = true
        } else {
            self.groupTools = defaults.bool(forKey: Keys.groupTools)
        }
        self.foldFinishedWork = defaults.object(forKey: Keys.foldFinishedWork) as? Bool ?? true
        self.foldThoughts = defaults.object(forKey: Keys.foldThoughts) as? Bool ?? true
        self.foldSections = defaults.object(forKey: Keys.foldSections) as? Bool ?? true
        // Only when there: removing nothing still posts a change, and `SettingsChanges` reads on each one.
        if defaults.object(forKey: Keys.legacyDemoteNotes) != nil { defaults.removeObject(forKey: Keys.legacyDemoteNotes) }
        self.demoteNotes = Self.storedDemoteNotes(defaults)
        self.promptStyle = defaults.string(forKey: Keys.promptStyle)
            .flatMap(PromptStyle.init(rawValue:)) ?? .defaultStyle
    }
}

/// Framing for prompt rows (`PromptRowView`).
enum PromptStyle: String, CaseIterable, Identifiable {
    /// Right-aligned, content-hugging soft pill with a hairline edge.
    case rightPill
    /// Left-aligned, content-hugging soft borderless wash.
    case leftWash
    /// Full-bleed edge-to-edge subtle structural band with top/bottom hairlines.
    case band
    /// Slim left accent rail paired with slightly firmer prompt text.
    case bar

    var id: String { rawValue }

    /// Used until the user picks a style from the transcript menu.
    static let defaultStyle: PromptStyle = .rightPill

    var title: String {
        switch self {
        case .rightPill: return "Right Soft Pill"
        case .leftWash: return "Left Soft Wash"
        case .band: return "Full-Bleed Band"
        case .bar: return "Accent Bar"
        }
    }

    var cliName: String {
        switch self {
        case .band: return "band"
        case .leftWash: return "left-wash"
        case .rightPill: return "right-pill"
        case .bar: return "bar"
        }
    }

    init?(cliName: String) {
        switch cliName.lowercased() {
        case "band": self = .band
        case "left-wash", "leftwash": self = .leftWash
        case "right-pill", "rightpill": self = .rightPill
        case "bar": self = .bar
        default: return nil
        }
    }

    /// Prompt body weight, or nil for the prose weight. Band and bar have no
    /// surface hugging the text, so one weight step sets the prompt apart from the answer.
    func bodyWeight(base: Typography.Weight) -> NSFont.Weight? {
        guard self == .bar || self == .band else { return nil }
        switch base {
        case .regular: return .medium
        case .medium: return .semibold
        case .semibold: return .bold
        case .bold: return .heavy
        }
    }

    /// Cycling order for bare `/prompt-style`.
    static let cycleOrder: [PromptStyle] = [.rightPill, .leftWash, .band, .bar]

    var next: PromptStyle {
        let order = Self.cycleOrder
        guard let idx = order.firstIndex(of: self) else { return .rightPill }
        return order[(idx + 1) % order.count]
    }
}

/// One settled tool or edit entry folded inside a `ToolGroupPayload`.
struct ToolGroupEntry: Equatable {
    enum Content: Equatable {
        case tool(PeekToolCall)
        case diff(DiffPayload)
    }

    let id: String
    let content: Content
    let depth: Int

    var toolName: String {
        switch content {
        case .tool(let call): return call.name
        case .diff(let diff): return diff.rawToolName
        }
    }

    var failed: Bool {
        switch content {
        case .tool(let call): return call.failed
        case .diff(let diff): return diff.failed
        }
    }

    /// A shell call that ran and exited non-zero without failing (grep found nothing).
    var exitedNonZero: Bool {
        if case .tool(let call) = content { return call.exitedNonZero }
        return false
    }

    var wasStopped: Bool {
        if case .tool(let call) = content { return call.wasStopped }
        return false
    }

    var failedAsCommand: Bool {
        if case .tool(let call) = content { return call.failedAsCommand }
        return failed
    }

    var elapsedSeconds: Double? {
        switch content {
        case .tool(let call): return call.elapsedSeconds
        case .diff(let diff): return diff.elapsedSeconds
        }
    }

    var isRunning: Bool {
        switch content {
        case .tool(let call): return call.isRunning
        case .diff(let diff): return diff.isPreview
        }
    }
}

/// Aggregated payload for one collapsed/expanded run of consecutive settled tools & edits,
/// or a collapsed settled work stretch combining demoted narration notes and tool runs.
struct ToolGroupPayload: Equatable {
    struct CategoryCount: Equatable {
        let key: String
        let singular: String
        let plural: String
        let count: Int

        var label: String {
            count == 1 ? singular : plural
        }
    }

    /// One chronological step inside a collapsed work stretch (`isWorkGroup == true`),
    /// preserving the narrative timeline for level-1 expansion and Hover Peek.
    enum WorkStep: Equatable {
        case note(id: String, excerpt: String, referenceDefinitions: String = "")
        case toolGroup(id: String, summary: String, elapsed: String?, failedCount: Int, succeededCount: Int)
        case entry(ToolGroupEntry)
        /// Where a background command or sub-agent ran in a sectioned stretch's timeline.
        /// Its row is in the sections above the rollup (listed, or folded into the
        /// `Commands` row), not counted among the rollup's entries.
        case marker(ToolGroupEntry)

        var id: String {
            switch self {
            case .note(let id, _, _): return id
            case .toolGroup(let id, _, _, _, _): return id
            case .entry(let entry), .marker(let entry): return entry.id
            }
        }
    }

    let entries: [ToolGroupEntry]
    let isExpanded: Bool
    /// Incremented when a newly finished tool folds into this group live; triggers the
    /// summary cross-fade when `TranscriptPreferences.foldSummaryFade` is on.
    let absorbPulse: UInt64
    /// Set for a nested-call group (a sub-agent's or workflow's calls under their parent):
    /// `1` while the parent or a nested call is active so the newest active call shows on a
    /// single steady line below the summary without bouncing rows underneath; `0` once settled
    /// so it collapses cleanly to a single-line group pill in scrollback.
    let windowRows: Int?
    /// The entry a one-row window keeps showing although a newer call has started: set by
    /// the document while that entry's line has not been up long enough to read
    /// (`TranscriptDocumentView.minimumTickerSeconds`).
    let pinnedWindowEntryID: String?
    /// Number of demoted narration notes folded into this work group (`0` for a pure tool group).
    let noteCount: Int
    /// Chronological work steps when `isWorkGroup` is true; empty for pure tool groups.
    let workSteps: [WorkStep]
    /// The one rollup of a sectioned stretch (`ToolGrouper.sectionStretches`): every
    /// tool and note between its background commands and sub-agents, which are listed in
    /// their own sections beside it. Expanded, it is the stretch's timeline.
    let isDigest: Bool
    /// A sectioned stretch's settled background commands, folded into their heading once
    /// there are more than `ToolGrouper.sectionListLimit` of them. The row reads as
    /// the `Commands` heading it replaces; expanded, it lists the commands again.
    let isCommandSection: Bool
    let isEditSection: Bool
    /// Sub-agents handed out together: one line where they were delegated, which only ticks
    /// them off. What they are doing now is in the agents section (`AgentsTail`).
    let isAgentReceipt: Bool
    /// Set on the row a finished turn's work folds into. Expanded, the rows it stands for
    /// follow it just as they were, at their own depth.
    let turnWork: TurnWork?
    /// Set on the row a section of a turn folds into; it opens the way `turnWork` does.
    let section: WorkSection?
    /// The row the live heading stands on (`LiveHeading`), which draws its line.
    var isLiveHeading = false
    /// A live heading with no work under it yet, so nothing to count.
    var isBareHeading: Bool { isLiveHeading && entries.isEmpty }
    var sectionTitle: String? {
        if isEditSection { return "Edits" }
        if isAgentReceipt { return ToolGrouper.agentSectionTitle }
        return isCommandSection ? ToolGrouper.commandSectionTitle : nil
    }

    init(
        entries: [ToolGroupEntry],
        isExpanded: Bool,
        absorbPulse: UInt64 = 0,
        windowRows: Int? = nil,
        pinnedWindowEntryID: String? = nil,
        noteCount: Int = 0,
        workSteps: [WorkStep] = [],
        isDigest: Bool = false,
        isCommandSection: Bool = false,
        isEditSection: Bool = false,
        isAgentReceipt: Bool = false,
        turnWork: TurnWork? = nil,
        section: WorkSection? = nil
    ) {
        self.entries = entries
        self.isExpanded = isExpanded
        self.absorbPulse = absorbPulse
        self.windowRows = windowRows
        self.pinnedWindowEntryID = pinnedWindowEntryID
        self.noteCount = noteCount
        self.workSteps = workSteps
        self.isDigest = isDigest
        self.isCommandSection = isCommandSection
        self.isEditSection = isEditSection
        self.isAgentReceipt = isAgentReceipt
        self.turnWork = turnWork
        self.section = section
    }

    func pinningWindowEntry(_ id: String?) -> ToolGroupPayload {
        ToolGroupPayload(
            entries: entries,
            isExpanded: isExpanded,
            absorbPulse: absorbPulse,
            windowRows: windowRows,
            pinnedWindowEntryID: id,
            noteCount: noteCount,
            workSteps: workSteps,
            isDigest: isDigest,
            isCommandSection: isCommandSection, isEditSection: isEditSection,
            isAgentReceipt: isAgentReceipt, turnWork: turnWork,
            section: section)
    }

    /// A row standing for a stretch of work with a timeline (`workSteps`), not one tool run.
    var isWorkGroup: Bool { noteCount > 0 || isDigest || turnWork != nil }

    var isNestedGroup: Bool { windowRows != nil }

    var totalCount: Int { entries.count }

    var runningCount: Int {
        entries.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
    }

    /// The newest entries a collapsed nested group shows; empty when settled or expanded.
    /// When capped to 1 row, prefers the newest running call so parallel finished siblings
    /// never hide active work, falling back to the latest entry while the parent is running.
    var windowEntries: [ToolGroupEntry] {
        guard let rows = windowRows, rows > 0, !isExpanded else { return [] }
        if rows == 1, let pinned = pinnedWindowEntryID, let held = entries.first(where: { $0.id == pinned }) {
            return [held]
        }
        if rows == 1, let active = entries.last(where: \.isRunning) {
            return [active]
        }
        return Array(entries.suffix(rows))
    }

    /// A background command that exits non-zero failed at its job; a tool in a pill that
    /// did (grep finding nothing) only has news, and a stopped job was somebody's choice.
    var failedCount: Int {
        entries.reduce(0) { $0 + ($1.failed || (isCommandSection && $1.failedAsCommand) ? 1 : 0) }
    }

    var succeededCount: Int {
        totalCount - failedCount - runningCount
    }

    var totalElapsedSeconds: Double? {
        var total: Double = 0
        var hasAny = false
        for entry in entries {
            if let elapsed = entry.elapsedSeconds, elapsed > 0 {
                total += elapsed
                hasAny = true
            }
        }
        return (hasAny && total >= 0.05) ? total : nil
    }

    var formattedTotalElapsed: String? {
        guard let total = totalElapsedSeconds else { return nil }
        return PeekToolCall.formatDuration(total)
    }

    /// A group's summed tool time is not how long the stretch took, so its row only shows
    /// it once it is long enough to mean something.
    static let rowElapsedFloorSeconds: Double = 10

    /// The duration a group's own row shows; the hover peek keeps every total.
    var rowElapsedText: String? {
        // Background commands overlap each other and the turn, so their sum times nothing.
        guard sectionTitle == nil, turnWork == nil else { return nil }
        let elapsed = totalElapsedSeconds.flatMap {
            $0 >= Self.rowElapsedFloorSeconds ? PeekToolCall.formatDuration($0) : nil
        }
        guard section != nil else { return elapsed }
        // The headline has the text, so how much work it was goes beside the time.
        guard !isExpanded else { return nil }
        let failed = failedCount > 0 ? "\(failedCount) failed" : nil
        return [toolCountText, failed, elapsed].compactMap { $0 }.joined(separator: " · ")
    }

    private var toolCountText: String { totalCount == 1 ? "1 tool" : "\(totalCount) tools" }

    /// Categories sorted by count descending, preserving first-seen order on ties.
    var categoryCounts: [CategoryCount] {
        var order: [String] = []
        var counts: [String: (singular: String, plural: String, total: Int)] = [:]
        for entry in entries {
            let cat = ToolGrouper.categoryNames(for: entry.toolName)
            if var existing = counts[cat.key] {
                existing.total += 1
                counts[cat.key] = existing
            } else {
                order.append(cat.key)
                counts[cat.key] = (cat.singular, cat.plural, 1)
            }
        }
        let indexed = order.enumerated().compactMap { (idx, key) -> (Int, CategoryCount)? in
            guard let info = counts[key] else { return nil }
            return (idx, CategoryCount(
                key: key,
                singular: info.singular,
                plural: info.plural,
                count: info.total))
        }
        return indexed
            .sorted { lhs, rhs in
                if lhs.1.count != rhs.1.count {
                    return lhs.1.count > rhs.1.count
                }
                return lhs.0 < rhs.0
            }
            .map(\.1)
    }

    /// Kinds a collapsed summary names before folding the rest into `+N more`. A tool
    /// group names one kind past the limit too: `+1 more` is no shorter than the kind it
    /// hides. A work group prints no `+N more`, so it simply stops at the limit.
    static let summaryKindLimit = 3

    struct SummaryPart: Equatable {
        enum Role: Equatable { case head, running, category, more, failed }
        let text: String
        let role: Role
    }

    /// Categories ordered with file-modifying kinds (`edit`, `write`) first, preserving
    /// count-descending and first-seen tie order within each partition.
    private var prioritizedCategoryCounts: [CategoryCount] {
        let counts = categoryCounts
        let isMutation: (CategoryCount) -> Bool = { $0.key == "edit" || $0.key == "write" }
        return counts.filter(isMutation) + counts.filter { !isMutation($0) }
    }

    /// The summary's pieces, joined with ` · `: a group of one kind is just `10 shells`;
    /// otherwise the total, then file edits/writes, then the biggest other kinds
    /// (`36 tools · 5 edits · 22 shells`), in the same order on every row so stacked
    /// summaries compare at a glance. Work groups omit `+N more` when capped and include
    /// the folded note count (`46 tools · 7 edits · 18 shells · 7 notes`).
    func summaryParts(capped: Bool) -> [SummaryPart] {
        if isBareHeading { return [] }
        if isAgentReceipt {
            return [SummaryPart(text: "Handed out \(totalCount)", role: .head)] + entries.compactMap { entry in
                guard case .tool(let call) = entry.content else { return nil }
                let title = call.delegateTitle.prefix(1).uppercased() + call.delegateTitle.dropFirst()
                return switch ToolCardView.glyphStatus(for: call) {
                case .succeeded: SummaryPart(text: "✓ " + title, role: .category)
                case .failed, .stopped: SummaryPart(text: "✕ " + title, role: .failed)
                default: SummaryPart(text: title, role: .category)
                }
            }
        }
        if let sectionTitle {
            return ToolGrouper.sectionHeadingParts(
                sectionTitle,
                [(totalCount - failedCount, "completed"), (failedCount, "failed")]
            ).enumerated().map { SummaryPart(text: $1, role: $0 == 0 ? .head : .category) }
        }
        let categories = prioritizedCategoryCounts
        var parts: [SummaryPart] = []
        func label(_ cat: CategoryCount) -> String { "\(cat.count) \(cat.label)" }
        if let section {
            // Open, the note itself follows; collapsed, the counts are at the row's end.
            parts.append(SummaryPart(text: isExpanded ? "Show less" : section.title, role: .head))
            guard !capped else { return parts }
            parts.append(SummaryPart(text: toolCountText, role: .category))
            parts += categories.map { SummaryPart(text: label($0), role: .category) }
            if failedCount > 0 {
                parts.append(SummaryPart(text: "\(failedCount) failed", role: .failed))
            }
            return parts
        }
        if let turnWork {
            // Collapsed, one short line: how long, how much, what changed, what went wrong.
            parts.append(SummaryPart(text: turnWork.title, role: .head))
            parts.append(SummaryPart(text: toolCountText, role: .category))
            for cat in categories where !capped || cat.key == "edit" || cat.key == "write" {
                parts.append(SummaryPart(text: label(cat), role: .category))
            }
            if !capped, noteCount > 0 {
                parts.append(SummaryPart(text: noteCount == 1 ? "1 note" : "\(noteCount) notes", role: .category))
            }
            if failedCount > 0 {
                parts.append(SummaryPart(text: "\(failedCount) failed", role: .failed))
            }
            return parts
        }
        if categories.isEmpty && noteCount > 0 {
            parts.append(SummaryPart(text: noteCount == 1 ? "1 note" : "\(noteCount) notes", role: .head))
            if failedCount > 0 {
                parts.append(SummaryPart(text: "\(failedCount) failed", role: .failed))
            }
            return parts
        }
        if categories.count == 1 {
            parts.append(SummaryPart(text: label(categories[0]), role: .head))
            if runningCount > 0 {
                parts.append(SummaryPart(text: "\(runningCount) running", role: .running))
            }
        } else {
            parts.append(SummaryPart(text: toolCountText, role: .head))
            if runningCount > 0 {
                parts.append(SummaryPart(text: "\(runningCount) running", role: .running))
            }
            let fitsUncapped = !isWorkGroup && categories.count <= Self.summaryKindLimit + 1
            let limit = capped && !fitsUncapped ? Self.summaryKindLimit : categories.count
            for cat in categories.prefix(limit) {
                parts.append(SummaryPart(text: label(cat), role: .category))
            }
            if !isWorkGroup, categories.count > limit {
                parts.append(SummaryPart(text: "+\(categories.count - limit) more", role: .more))
            }
        }
        if noteCount > 0 {
            parts.append(SummaryPart(text: noteCount == 1 ? "1 note" : "\(noteCount) notes", role: .category))
        }
        if failedCount > 0 {
            parts.append(SummaryPart(text: "\(failedCount) failed", role: .failed))
        }
        return parts
    }

    /// The collapsed row's text (capped): used for Find, copy and height estimates.
    var plainSummaryText: String {
        summaryParts(capped: true).map(\.text).joined(separator: " · ")
    }

    /// Every kind, uncapped: for accessibility and the hover peek.
    var fullSummaryText: String {
        summaryParts(capped: false).map(\.text).joined(separator: " · ")
    }
}

/// Pure projection engine that folds runs of consecutive settled tool/edit calls into
/// expandable `ToolGroupPayload` rows while keeping active running tools visible below.
enum ToolGrouper {
    struct Projection {
        let items: [TranscriptItem]
        /// Maps each folded raw item ID (e.g. `"call-123"`) to its owning `.toolGroup` item ID.
        let groupIDByRawItemID: [String: String]
        /// Maps each row of a demoted message to the `.narration` row standing in for it.
        var narrationIDByRawItemID: [String: String] = [:]
    }

    /// Prefix for outer work-block `.toolGroup` rows combining notes and settled tool runs.
    static let workGroupIDPrefix = "work-group-"

    /// Active live rows a collapsed nested-call group shows while its parent is running.
    /// Collapses to 0 once the parent and nested calls settle so scrollback stays compact.
    static let nestedWindowRows = 1

    /// Spacing between a parent heading nested calls and its indented child group.
    static func parentSpacingAfter(isExpanded: Bool) -> CGFloat {
        isExpanded ? 4 : 2
    }

    static func isDelegateTool(_ name: String) -> Bool {
        switch name.lowercased() {
        case "delegate_task", "delegate", "invoke_subagent":
            return true
        default:
            return false
        }
    }

    /// Whether a row joins a run of tool calls that folds into one group. Sub-agents and
    /// background jobs are followed on their own rows. A failure folds like any other call:
    /// most are retried straight away, and the group's summary counts them.
    static func isGroupable(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .tool(let call, _):
            return !isDelegateTool(call.name) && !call.isBackgroundJob
        case .diff:
            return true
        default:
            return false
        }
    }

    /// Concise single-line ticker for a nested tool/diff call shown inline on its
    /// parent sub-agent's row. Only shorten the ticker, never the expanded child.
    static func nestedTicker(for item: TranscriptItem) -> String {
        let text: String
        switch item.payload {
        case .tool(let call, _):
            return nestedTicker(for: call)
        case .diff(let diff, _):
            text = activity(name: diff.rawToolName, detail: diff.path)
                ?? DiffCardView.summaryLine(for: diff)
        default:
            return ""
        }
        return tickerLine(text)
    }

    static func nestedTicker(for call: PeekToolCall) -> String {
        let detail = call.collapsedSummaryText
        return tickerLine(activity(name: call.name, detail: detail, purpose: call.purpose, command: call.command)
            ?? [call.displayName, detail].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private static func tickerLine(_ text: String) -> String {
        let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return oneLine.count > 100 ? String(oneLine.prefix(100)) + "…" : oneLine
    }

    private static func activity(
        name: String, detail: String, purpose: String = "", command: String = ""
    ) -> String? {
        guard !detail.isEmpty else { return nil }
        let verb: String
        switch name.lowercased() {
        case "read_file", "read": verb = "Reading"
        case "edit_file", "edit": verb = "Editing"
        case "write_file", "write", "create": verb = "Writing"
        case "search_files", "grep", "search":
            // The host quotes the pattern before appending its path and glob.
            if let match = detail.prefixMatch(of: #/("(?:[^"\\]|\\.)*") in /#) {
                return "Searching for \(match.1)"
            }
            return "Searching for \(detail)"
        case "list_files", "list_directory": return "Listing files in \(detail)"
        case "find_files", "find": return "Finding \(detail)"
        case "wait_for_job": return "Waiting for \(detail)"
        case "shell", "bash", "run_command", "start_command":
            if !purpose.isEmpty { return purpose.prefix(1).uppercased() + purpose.dropFirst() }
            return shellActivity(command.isEmpty ? detail : command) ?? "Running \(detail)"
        default: return nil
        }
        let path = detail.components(separatedBy: " → ")[0]
        return "\(verb) \((path as NSString).lastPathComponent)"
    }

    /// Recognize only a complete, simple command, never a prefix of a pipeline or script.
    private static func shellActivity(_ command: String) -> String? {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = line.prefixMatch(of: #/cd +[\w./~-]+ *(?:;|&&) */#)
        let body = line.dropFirst(prefix?.output.count ?? 0)
        if let read = body.wholeMatch(of: #/(?:head(?: +-(?:n +)?\d+)?|cat) +([\w./][\w./-]*)/#) {
            return "Reading \((String(read.1) as NSString).lastPathComponent)"
        }
        if let search = body.wholeMatch(of: #/(?:rg|grep) +(?:-[niFw]+ +)*'(?!-)([^'\r\n]+)'(?: +[\w./][\w./-]*)*/#) {
            return "Searching for \(search.1)"
        }
        return nil
    }

    static func isActive(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .tool(let call, _):
            return call.isRunning
        case .diff(let diff, _):
            return diff.isPreview
        default:
            return false
        }
    }

    /// Plan bookkeeping from every agent backend (pcode's planning tools, the harness's
    /// `update_task_status`, and other agents' `update_steps` / `update_plan` / `TodoWrite`).
    static let planToolNames: Set<String> = [
        "write_plan", "read_plan", "add_task", "remove_task", "update_task_statuses",
        "update_task_status", "update_steps", "update_plan", "todowrite",
    ]

    static func isPlanTool(_ toolName: String) -> Bool {
        planToolNames.contains(toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func categoryNames(for toolName: String) -> (key: String, singular: String, plural: String) {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Bookkeeping reads as what it is for, not as each tool's raw name.
        if planToolNames.contains(lower) { return ("plan", "plan update", "plan updates") }
        switch lower {
        case "shell", "run_command", "bash", "start_command", "check_command", "stop_command",
             "wait_for_job", "job_output", "stop_job":
            return ("shell", "shell", "shells")
        case "edit_file", "edit":
            return ("edit", "edit", "edits")
        case "write_file", "write", "create":
            return ("write", "write", "writes")
        case "read_file", "read":
            return ("read", "read", "reads")
        case "search_files", "grep", "search":
            return ("search", "search", "searches")
        case "find_files", "list_files", "find":
            return ("find", "find", "finds")
        case "list_directory":
            return ("list", "list", "lists")
        case "create_directory":
            return ("mkdir", "mkdir", "mkdirs")
        case "file_info":
            return ("stat", "file info", "file info")
        case "read_tool_result":
            return ("result", "result", "results")
        case "grep_tool_result":
            return ("result_search", "result search", "result searches")
        case "run_code":
            return ("code", "code run", "code runs")
        case "run_workflow":
            return ("workflow", "workflow", "workflows")
        case "delegate_task", "delegate", "invoke_subagent":
            return ("subagent", "sub-agent", "sub-agents")
        case "review_worker", "manage_worker", "task_worktree":
            return ("worker", "worker step", "worker steps")
        case "ask_user":
            return ("question", "question", "questions")
        case "request_secret":
            return ("secret", "secret request", "secret requests")
        case "secret_request":
            return ("http", "HTTP request", "HTTP requests")
        case "search_sessions", "read_session":
            return ("session", "session", "sessions")
        case "web_search":
            return ("web_search", "web search", "web searches")
        case "get_page", "fetch_url":
            return ("fetch", "fetch", "fetches")
        case "load_capability":
            return ("capability", "capability", "capabilities")
        case "search_tools":
            return ("tool_search", "tool search", "tool searches")
        default:
            let cleaned = lower.isEmpty ? "tool" : lower.replacingOccurrences(of: "_", with: " ")
            return (cleaned, cleaned, cleaned)
        }
    }

    /// Project canonical `rawItems` into display `items`.
    ///
    /// `heldOpenIDs` are settled items that keep their own card as if still running, so a
    /// call that finishes in milliseconds is readable before it folds into its group.
    /// With `demoteNotes`, messages followed by a tool row in the same turn collapse into
    /// one `.narration` row first (`Narration`), unless listed in `expandedNoteIDs`.
    static func project(
        rawItems: [TranscriptItem],
        groupTools: Bool,
        hideThinking: Bool = false,
        expandedGroupIDs: Set<String>,
        absorbPulses: [String: UInt64],
        heldOpenIDs: Set<String> = [],
        demoteNotes: Bool = false,
        expandedNoteIDs: Set<String> = [],
        expansion: GroupExpansion = .init(),
        listedSectionIDs: Set<String> = []
    ) -> Projection {
        // Questions become rows of their own below, so note who is waiting on one first.
        let askingAgentRowIDs = Set(rawItems.compactMap { item -> String? in
            guard case .tool(let call, _) = item.payload, call.isRunning,
                  let prompt = call.workerPrompt, prompt.source == "worker_question" else { return nil }
            return prompt.delegateCallID.map { "call-" + $0 }
        })
        // A worker arrival may be anchored to a thinking row that's about to disappear.
        var rawItems = TranscriptItem.projectWorkerPrompts(in: rawItems)
        if hideThinking { rawItems.removeAll { $0.kind == .thinking } }
        var narrationMap: [String: String] = [:]
        if demoteNotes {
            let notes = Narration.project(rawItems: rawItems, expandedIDs: expandedNoteIDs)
            rawItems = notes.items
            narrationMap = notes.narrationIDByRawItemID
        }
        guard groupTools else {
            for (index, item) in rawItems.enumerated() where askingAgentRowIDs.contains(item.id) {
                guard case .tool(let call, let isExpanded) = item.payload, call.isRunning else { continue }
                let asking = DelegateNestedSummary(
                    totalCount: 0, failedCount: 0, runningCount: 0, activeTicker: nil, awaitsAnswer: true)
                rawItems[index] = item.withPayload(.tool(call.withNestedSummary(asking), isExpanded: isExpanded))
            }
            return Projection(items: rawItems, groupIDByRawItemID: [:], narrationIDByRawItemID: narrationMap)
        }
        let steps = ThinkingSteps.merge(rawItems, expanded: expandedGroupIDs)
        rawItems = steps.rows

        // Keep file changes out of both inner folds when a stretch will list them separately.
        let listedEdits = sectionEditIDs(in: rawItems, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap)
        var out: [TranscriptItem] = []
        out.reserveCapacity(rawItems.count)
        var groupMap = steps.owners
        // Collapsed tool groups' rows, for an expanded work group to show without their header.
        var toolGroupBodies: [String: [TranscriptItem]] = [:]
        /// Sub-agents whose report already has a line where it arrived.
        let reportedRowIDs = Set(rawItems.compactMap(\.reportingRowID))
        /// Settled calls auto-expand gave their own rows instead of folding them into a pill.
        var liftedIDs: Set<String> = []

        /// One past the last nested child of the item at `index` (`index + 1` when it has none).
        func blockEnd(_ index: Int) -> Int {
            let depth = rawItems[index].depth
            var end = index + 1
            while end < rawItems.count && rawItems[end].depth > depth {
                end += 1
            }
            return end
        }

        /// One past the run member starting at `index`, or nil when it can't join a run.
        /// Only standalone groupable tools and edits join runs; sub-agents and parents with
        /// nested children stay their own rows so scrollback height never shifts behind them.
        func memberEnd(at index: Int) -> Int? {
            let candidate = rawItems[index]
            let end = blockEnd(index)
            guard end == index + 1, !listedEdits.contains(candidate.id), isGroupable(candidate) else { return nil }
            return end
        }

        func setLastSpacing(_ spacing: CGFloat) {
            guard let last = out.last else { return }
            out[out.count - 1] = last.withSpacingAfter(spacing)
        }

        /// Emit a sub-agent as a single fixed-height row carrying its nested call count and
        /// live ticker inline (no separate nested group row). Expanding the sub-agent mounts
        /// its nested calls directly underneath at `depth + 1`.
        func appendDelegateBlock(_ range: Range<Int>) {
            let parent = rawItems[range.lowerBound]
            guard case .tool(let call, let isExpanded) = parent.payload else {
                out.append(parent)
                return
            }
            let children = rawItems[(range.lowerBound + 1)..<range.upperBound]
            var toolChildren: [TranscriptItem] = []
            var others: [TranscriptItem] = []
            var failedCount = 0
            var runningCount = 0
            let awaitsAnswer = askingAgentRowIDs.contains(parent.id)
            var scan = range.lowerBound + 1
            while scan < range.upperBound {
                let child = rawItems[scan]
                switch child.payload {
                case .tool(let childCall, _):
                    toolChildren.append(child)
                    if childCall.failed { failedCount += 1 }
                    if childCall.isRunning { runningCount += 1 }
                    groupMap[child.id] = parent.id
                    scan += 1
                case .diff(let diff, _):
                    toolChildren.append(child)
                    if diff.failed { failedCount += 1 }
                    if diff.isPreview { runningCount += 1 }
                    groupMap[child.id] = parent.id
                    scan += 1
                default:
                    if child.depth == parent.depth + 1 || !isExpanded {
                        others.append(child)
                    }
                    scan += 1
                }
            }

            let nestedSummary: DelegateNestedSummary?
            if toolChildren.isEmpty, !awaitsAnswer {
                nestedSummary = nil
            } else {
                let active = call.isRunning || runningCount > 0
                let tickerItem = active ? (toolChildren.last(where: isActive) ?? toolChildren.last) : nil
                let ticker = tickerItem.map(Self.nestedTicker(for:))
                nestedSummary = DelegateNestedSummary(
                    totalCount: toolChildren.count,
                    failedCount: failedCount,
                    runningCount: runningCount,
                    activeTicker: (ticker?.isEmpty == false) ? ticker : nil,
                    awaitsAnswer: awaitsAnswer && call.isRunning)
            }

            let trailingSpacing = children.last.map { max($0.spacingAfter, parent.spacingAfter) } ?? parent.spacingAfter
            let parentSpacing: CGFloat = (isExpanded && !toolChildren.isEmpty) ? 4 : trailingSpacing
            out.append(TranscriptItem(
                id: parent.id,
                payload: .tool(call.withNestedSummary(nestedSummary), isExpanded: isExpanded),
                spacingAfter: parentSpacing,
                revision: parent.revision,
                depth: parent.depth))

            if isExpanded {
                var childIdx = range.lowerBound + 1
                while childIdx < range.upperBound {
                    let child = rawItems[childIdx]
                    let childEnd = min(blockEnd(childIdx), range.upperBound)
                    if case .tool(let childCall, _) = child.payload, childCall.isDelegate, childEnd > childIdx + 1 {
                        appendDelegateBlock(childIdx..<childEnd)
                        let isLast = (childEnd == range.upperBound) && others.isEmpty
                        setLastSpacing(isLast ? trailingSpacing : 4)
                        childIdx = childEnd
                    } else if case .tool = child.payload {
                        let hasMoreTools = rawItems[(childIdx + 1)..<range.upperBound].contains {
                            $0.kind == .tool || $0.kind == .diff
                        }
                        out.append(child.withSpacingAfter((!hasMoreTools && others.isEmpty) ? trailingSpacing : 4))
                        childIdx += 1
                    } else if case .diff = child.payload {
                        let hasMoreTools = rawItems[(childIdx + 1)..<range.upperBound].contains {
                            $0.kind == .tool || $0.kind == .diff
                        }
                        out.append(child.withSpacingAfter((!hasMoreTools && others.isEmpty) ? trailingSpacing : 4))
                        childIdx += 1
                    } else {
                        childIdx += 1
                    }
                }
            }
            out.append(contentsOf: others)
        }

        /// A parent row and its nested window, as a parent shows outside any group,
        /// shifted `depthShift` levels deeper (inside an expanded group).
        func appendParentBlock(_ range: Range<Int>, depthShift: Int) {
            let parent = rawItems[range.lowerBound].withDepth(rawItems[range.lowerBound].depth + depthShift)
            let parentIsExpanded: Bool = {
                if case .tool(_, let expanded) = parent.payload { return expanded }
                return false
            }()
            // Tuck a collapsed parent's nested group tightly underneath it so the pair
            // reads as one unit, separate from following siblings.
            out.append(parent.withSpacingAfter(Self.parentSpacingAfter(isExpanded: parentIsExpanded)))
            let children = rawItems[(range.lowerBound + 1)..<range.upperBound].map {
                $0.withDepth($0.depth + depthShift)
            }
            appendNestedWindow(
                children: children[...],
                depth: parent.depth + 1,
                parentIsActive: isActive(parent),
                expandedGroupIDs: expandedGroupIDs,
                into: &out,
                groupMap: &groupMap)
        }

        func appendMember(_ range: Range<Int>, depthShift: Int) {
            if range.count == 1 {
                let item = rawItems[range.lowerBound]
                out.append(item.withDepth(item.depth + depthShift))
            } else {
                appendParentBlock(range, depthShift: depthShift)
            }
        }

        // Only fold an explicit delegation retry when the next attempt at the same
        // assignment succeeded. Keep unrelated failures and pending retries visible.
        func recoveredDelegate(at index: Int) -> Bool {
            guard index + 1 < rawItems.count,
                  case .tool(let attempt, _) = rawItems[index].payload,
                  attempt.failed, !attempt.isRunning,
                  let retry = attempt.detail.range(of: " → Retry requested"),
                  rawItems[index + 1].depth == rawItems[index].depth,
                  case .tool(let replacement, _) = rawItems[index + 1].payload,
                  replacement.isDelegate, !replacement.failed, !replacement.isRunning,
                  replacement.canExpand || blockEnd(index + 1) > index + 2 else { return false }
            // The first call can lack an agent name, so compare the task, not the role.
            let subject = attempt.detail[..<retry.lowerBound]
            guard let separator = subject.range(of: " · ") else { return false }
            let task = subject[separator.upperBound...]
            guard !task.isEmpty, task != "assignment unavailable" else { return false }
            // A normal return can also mean the request was rejected before launch.
            let completion = " → Completed"
            guard replacement.detail.hasSuffix(completion) else { return false }
            let title = replacement.detail.dropLast(completion.count)
            return title == task || title.hasSuffix(" · " + task)
        }

        var i = 0
        while i < rawItems.count {
            let item = rawItems[i]
            guard memberEnd(at: i) != nil else {
                let end = blockEnd(i)
                if case .tool(let call, _) = item.payload, call.isDelegate {
                    // Count siblings, not their expanded children. Keep each original row
                    // mounted and in sequence; only the heading changes as work settles.
                    let start = out.count, firstRaw = i
                    var running = 0, completed = 0, unsuccessful = 0
                    repeat {
                        let recovered = recoveredDelegate(at: i) ? rawItems[i] : nil
                        if recovered != nil { i += 1 }
                        let next = blockEnd(i)
                        let row = out.count
                        appendDelegateBlock(i..<next)
                        if let recovered {
                            groupMap[recovered.id] = rawItems[i].id
                            if case .tool(_, true) = rawItems[i].payload {
                                out.insert(recovered.withDepth(item.depth + 1), at: row + 1)
                            }
                        }
                        if case .tool(let agent, _) = out[row].payload {
                            if agent.isRunning || (agent.nestedSummary?.runningCount ?? 0) > 0 {
                                running += 1
                            } else if agent.failed {
                                unsuccessful += 1
                            } else {
                                completed += 1
                            }
                        }
                        i = next
                        guard i < rawItems.count, rawItems[i].depth == item.depth,
                              case .tool(let sibling, _) = rawItems[i].payload, sibling.isDelegate
                        else { break }
                    } while true
                    if running + completed + unsuccessful > 1, item.depth == 0 {
                        let receiptID = agentReceiptIDPrefix + item.id
                        let isExpanded = expandedGroupIDs.contains(receiptID)
                        let rows = Array(out[start...])
                        out.removeSubrange(start...)
                        out.append(agentReceipt(id: receiptID, of: rows, isExpanded: isExpanded))
                        if isExpanded {
                            out += rows.map { $0.withDepth($0.depth + 1) }
                        } else {
                            // Nested calls too: their own row is not on display to stand for them.
                            for raw in rawItems[firstRaw..<i] { groupMap[raw.id] = receiptID }
                            // Reports the agents' own rows would have shown.
                            let reports = rows.filter { $0.depth == item.depth && !reportedRowIDs.contains($0.id) }
                                .compactMap(\.workerReportRow)
                            for (index, report) in reports.enumerated() {
                                out.append(index + 1 < reports.count ? report.withSpacingAfter(2) : report)
                            }
                        }
                    } else if running + completed + unsuccessful > 1 {
                        let done = completed + unsuccessful
                        let heading = running > 0
                            ? "\(agentSectionTitle)\(headingSeparator)\(done) of \(done + running) done"
                            : sectionHeading(
                                agentSectionTitle, [(completed, "completed"), (unsuccessful, "incomplete")])
                        out.insert(TranscriptItem(
                            id: "agents-\(item.id)", payload: .note(text: heading, tone: .agentHeading),
                            spacingAfter: headingSpacingAfter, depth: item.depth), at: start)
                    }
                } else if end > i + 1 {
                    // A non-delegate parent's nested calls (e.g. a workflow) stream into one
                    // indented group below it: 1 steady active line while working, collapsing
                    // to a single summary pill once the parent settles.
                    appendParentBlock(i..<end, depthShift: 0)
                    i = end
                } else {
                    out.append(item)
                    i += 1
                }
                continue
            }

            let runDepth = item.depth
            var members: [Range<Int>] = []
            while i < rawItems.count, rawItems[i].depth == runDepth, let end = memberEnd(at: i) {
                members.append(i..<end)
                i = end
            }
            let trailingSpacing = rawItems[members[members.count - 1].upperBound - 1].spacingAfter
            let groupID = "tool-group-\(rawItems[members[0].lowerBound].id)"
            let isExpanded = expandedGroupIDs.contains(groupID)
            // Auto-expand lifts matching calls (none by default) out as their own rows and
            // leaves the rest of the run folded, rather than opening every row around one edit.
            let liftsMatches = !isExpanded && expansion.opens(groupID, when: true)

            var settled: [Range<Int>] = []
            var active: [Range<Int>] = []
            for member in members {
                let head = rawItems[member.lowerBound]
                // Once a group is expanded, its rows stay mounted in place at `depth + 1`,
                // so held-open settled rows belong in `settled` immediately rather than
                // lingering outside `payload.entries` until their hold timer expires. A
                // lifted row never folds, so its hold changes nothing either.
                let lifts = liftsMatches && !isActive(head) && expansion.matches(head)
                if lifts { liftedIDs.insert(head.id) }
                if isActive(head) || (!isExpanded && !lifts && heldOpenIDs.contains(head.id)) {
                    active.append(member)
                } else {
                    settled.append(member)
                }
            }

            // Only active items (nothing finished yet): show full active cards as-is.
            if settled.isEmpty {
                for member in active { appendMember(member, depthShift: 0) }
                continue
            }

            let lifted = liftsMatches ? settled.filter { liftedIDs.contains(rawItems[$0.lowerBound].id) } : []
            let folded = lifted.isEmpty ? settled : settled.filter { !liftedIDs.contains(rawItems[$0.lowerBound].id) }

            // At most one call left to fold (a lone settled call, edit or finished parent, or
            // a run that is all lifted calls): every settled call keeps its own row, in order,
            // even while another tool runs below.
            if folded.count <= 1 {
                for member in settled { appendMember(member, depthShift: 0) }
                for member in active { appendMember(member, depthShift: 0) }
                continue
            }

            var entries: [ToolGroupEntry] = []
            entries.reserveCapacity(folded.count)
            for member in folded {
                // A folded parent's nested rows belong to the pill too, so revealing one
                // expands the pill first.
                for index in member { groupMap[rawItems[index].id] = groupID }
                let head = rawItems[member.lowerBound]
                switch head.payload {
                case .tool(let call, _):
                    entries.append(ToolGroupEntry(id: head.id, content: .tool(call), depth: head.depth))
                case .diff(let diff, _):
                    entries.append(ToolGroupEntry(id: head.id, content: .diff(diff), depth: head.depth))
                default:
                    break
                }
            }

            let pulse = absorbPulses[groupID] ?? 0
            let groupPayload = ToolGroupPayload(
                entries: entries,
                isExpanded: isExpanded,
                absorbPulse: pulse)

            let groupSpacing: CGFloat
            if isExpanded {
                groupSpacing = 4
            } else if !active.isEmpty || !lifted.isEmpty {
                groupSpacing = 5
            } else {
                groupSpacing = trailingSpacing
            }

            out.append(TranscriptItem(
                id: groupID,
                payload: .toolGroup(groupPayload),
                spacingAfter: groupSpacing,
                revision: 0,
                depth: runDepth))

            if isExpanded {
                for (idx, member) in settled.enumerated() {
                    let isLastInRun = (idx == settled.count - 1) && active.isEmpty
                    appendMember(member, depthShift: 1)
                    if member.count == 1 || isLastInRun {
                        setLastSpacing(isLastInRun ? trailingSpacing : 4)
                    }
                }
            } else if !narrationMap.isEmpty {
                // A collapsed group's rows as an expanded work group flattens them. Run
                // members are single rows (`memberEnd`), so each is just its raw row. Lifted
                // rows go back in their place, so the work group reads in order.
                let lastIdx = settled.count - 1
                toolGroupBodies[groupID] = settled.enumerated().map { idx, member in
                    let row = rawItems[member.lowerBound]
                    let spacing = (idx == lastIdx && active.isEmpty) ? trailingSpacing : 4
                    return row.withDepth(row.depth + 1).withSpacingAfter(spacing)
                }
            }

            for (idx, member) in lifted.enumerated() {
                appendMember(member, depthShift: 0)
                setLastSpacing(idx == lifted.count - 1 && active.isEmpty ? trailingSpacing : 5)
            }

            let activeShift = isExpanded ? 1 : 0
            for (idx, member) in active.enumerated() {
                let isLastInRun = (idx == active.count - 1)
                appendMember(member, depthShift: activeShift)
                if member.count == 1 || isLastInRun {
                    setLastSpacing(isLastInRun ? trailingSpacing : (isExpanded ? 4 : 5))
                }
            }
        }

        if demoteNotes {
            let folded = foldWorkBlocks(
                items: out,
                expansion: expansion, listedEdits: listedEdits, liftedIDs: liftedIDs,
                expandedGroupIDs: expandedGroupIDs,
                absorbPulses: absorbPulses,
                heldOpenIDs: heldOpenIDs,
                narrationMap: narrationMap,
                groupMap: groupMap,
                toolGroupBodies: toolGroupBodies)
            out = folded.items
            groupMap = folded.groupMap
        }
        let sectioned = sectionStretches(
            items: out,
            rawItems: rawItems,
            expandedGroupIDs: expandedGroupIDs,
            absorbPulses: absorbPulses,
            heldOpenIDs: heldOpenIDs,
            narrationMap: narrationMap,
            groupMap: groupMap,
            expansion: expansion, listedSectionIDs: listedSectionIDs)
        return Projection(
            items: sectioned.items,
            groupIDByRawItemID: sectioned.groupMap,
            narrationIDByRawItemID: narrationMap)
    }

    private struct WorkUnit {
        let isNote: Bool
        let isExpandedToolGroup: Bool
        let endIndex: Int
        let step: ToolGroupPayload.WorkStep
        let items: [TranscriptItem]
        let entries: [ToolGroupEntry]
        let trailingActive: [TranscriptItem]
    }

    private static func parseWorkUnit(
        at index: Int,
        in items: [TranscriptItem],
        heldOpenIDs: Set<String>,
        narrationMap: [String: String]
    ) -> (unit: WorkUnit, nextIndex: Int, stopStretch: Bool)? {
        let item = items[index]
        guard item.depth == 0 else { return nil }

        switch item.payload {
        case .narration(let note):
            let noteID = item.id
            var end = index + 1
            while end < items.count && narrationMap[items[end].id] == noteID {
                end += 1
            }
            return (
                WorkUnit(
                    isNote: true,
                    isExpandedToolGroup: false,
                    endIndex: end,
                    step: .note(id: noteID, excerpt: note.excerpt, referenceDefinitions: note.referenceDefinitions),
                    items: Array(items[index..<end]),
                    entries: [],
                    trailingActive: []),
                end,
                false
            )

        // Where sub-agents were handed out stays in sight, as a lone sub-agent's row does.
        case .toolGroup(let group) where !group.isNestedGroup && !group.isAgentReceipt && group.runningCount == 0:
            var end = index + 1
            var settledChildren: [TranscriptItem] = []
            var activeChildren: [TranscriptItem] = []
            if group.isExpanded {
                while end < items.count && items[end].depth > item.depth {
                    let child = items[end]
                    if !activeChildren.isEmpty || isActive(child) {
                        activeChildren.append(child)
                    } else {
                        settledChildren.append(child)
                    }
                    end += 1
                }
            }
            let step = ToolGroupPayload.WorkStep.toolGroup(
                id: item.id,
                summary: group.plainSummaryText,
                elapsed: group.formattedTotalElapsed,
                failedCount: group.failedCount,
                succeededCount: group.succeededCount)
            return (
                WorkUnit(
                    isNote: false,
                    isExpandedToolGroup: group.isExpanded,
                    endIndex: end,
                    step: step,
                    items: [item] + settledChildren,
                    entries: group.entries,
                    trailingActive: activeChildren),
                end,
                !activeChildren.isEmpty
            )

        case .tool(let call, _) where isGroupable(item) && !isActive(item) && !heldOpenIDs.contains(item.id):
            let hasNested = (index + 1 < items.count) && items[index + 1].depth > item.depth
            guard !hasNested else { return nil }
            let entry = ToolGroupEntry(id: item.id, content: .tool(call), depth: item.depth)
            return (
                WorkUnit(
                    isNote: false,
                    isExpandedToolGroup: false,
                    endIndex: index + 1,
                    step: .entry(entry),
                    items: [item],
                    entries: [entry],
                    trailingActive: []),
                index + 1,
                false
            )

        case .diff(let diff, _) where !isActive(item) && !heldOpenIDs.contains(item.id):
            let hasNested = (index + 1 < items.count) && items[index + 1].depth > item.depth
            guard !hasNested else { return nil }
            let entry = ToolGroupEntry(id: item.id, content: .diff(diff), depth: item.depth)
            return (
                WorkUnit(
                    isNote: false,
                    isExpandedToolGroup: false,
                    endIndex: index + 1,
                    step: .entry(entry),
                    items: [item],
                    entries: [entry],
                    trailingActive: []),
                index + 1,
                false
            )

        default:
            return nil
        }
    }

    /// Split an expanded inner `.toolGroup` unit at its first `heldOpenIDs` child when the
    /// outer work group is collapsed, keeping only earlier settled children inside the work
    /// group and leaving held-open / following siblings visible outside at `depth = 0`.
    private static func splitExpandedInnerUnitAtHeldOpen(
        _ unit: WorkUnit,
        heldOpenIDs: Set<String>
    ) -> (keptUnit: WorkUnit?, extracted: [TranscriptItem])? {
        guard unit.isExpandedToolGroup, !heldOpenIDs.isEmpty else { return nil }
        let settledChildren = Array(unit.items.dropFirst())
        guard let firstHeldIdx = settledChildren.firstIndex(where: { heldOpenIDs.contains($0.id) }) else {
            return nil
        }
        let keptChildren = Array(settledChildren[..<firstHeldIdx])
        let extracted = Array(settledChildren[firstHeldIdx...]) + unit.trailingActive
        let keptIDs = Set(keptChildren.map(\.id))
        let keptEntries = unit.entries.filter { keptIDs.contains($0.id) }
        let keptUnit: WorkUnit?
        if keptEntries.count >= 2 {
            let rebuilt = ToolGroupPayload(entries: keptEntries, isExpanded: false)
            let step = ToolGroupPayload.WorkStep.toolGroup(
                id: unit.step.id,
                summary: rebuilt.plainSummaryText,
                elapsed: rebuilt.formattedTotalElapsed,
                failedCount: rebuilt.failedCount,
                succeededCount: rebuilt.succeededCount)
            keptUnit = WorkUnit(
                isNote: false,
                isExpandedToolGroup: false,
                endIndex: unit.endIndex,
                step: step,
                items: [],
                entries: keptEntries,
                trailingActive: [])
        } else if keptEntries.count == 1 {
            let entry = keptEntries[0]
            keptUnit = WorkUnit(
                isNote: false,
                isExpandedToolGroup: false,
                endIndex: unit.endIndex,
                step: .entry(entry),
                items: [],
                entries: keptEntries,
                trailingActive: [])
        } else {
            keptUnit = nil
        }
        return (keptUnit, extracted)
    }

    private static func workGroupAnchorID(for firstUnit: WorkUnit) -> String {
        let firstItem = firstUnit.items[0]
        if case .toolGroup(let inner) = firstItem.payload {
            return inner.entries.first?.id ?? firstItem.id
        }
        return firstItem.id
    }

    /// Fold contiguous settled top-level runs mixing demoted notes and settled tools/groups
    /// into one expandable work-group row (`work-group-<anchor>`), keeping pure tool runs
    /// and active/sub-agent/background rows untouched.
    ///
    /// Visible `.thinking` rows split a work stretch chronologically without changing whether
    /// its sub-groups open: auto-expand and manual expansion on the enclosing thinking-agnostic
    /// stretch propagate across `.thinking` separators while still honoring per-group collapses.
    private static func foldWorkBlocks(
        items: [TranscriptItem],
        expansion: GroupExpansion, listedEdits: Set<String>, liftedIDs: Set<String>,
        expandedGroupIDs: Set<String>,
        absorbPulses: [String: UInt64],
        heldOpenIDs: Set<String>,
        narrationMap: [String: String],
        groupMap: [String: String],
        toolGroupBodies: [String: [TranscriptItem]]
    ) -> (items: [TranscriptItem], groupMap: [String: String]) {
        guard !narrationMap.isEmpty, items.count > 1 else {
            return (items, groupMap)
        }
        // Lifted rows settle in place (`project`), so a hold on one doesn't keep it out.
        let heldOpenIDs = liftedIDs.isEmpty ? heldOpenIDs : heldOpenIDs.subtracting(liftedIDs)
        struct WorkSubStretch {
            let start: Int
            let end: Int
            let units: [WorkUnit]
        }

        var rawIDsByNarrationID: [String: [String]] = [:]
        for (rawID, noteID) in narrationMap {
            rawIDsByNarrationID[noteID, default: []].append(rawID)
        }

        var out: [TranscriptItem] = []
        out.reserveCapacity(items.count)
        var newGroupMap = groupMap

        var i = 0
        while i < items.count {
            var subStretches: [WorkSubStretch] = []
            var separators: [Range<Int>] = []
            var cursor = i
            while cursor < items.count {
                let subStart = cursor
                var units: [WorkUnit] = []
                var stoppedEarly = false
                while cursor < items.count,
                      !listedEdits.contains(items[cursor].id),
                      let parsed = parseWorkUnit(
                        at: cursor, in: items, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap)
                {
                    units.append(parsed.unit)
                    cursor = parsed.nextIndex
                    if parsed.stopStretch {
                        stoppedEarly = true
                        break
                    }
                }
                guard !units.isEmpty else { break }
                subStretches.append(WorkSubStretch(start: subStart, end: cursor, units: units))
                if stoppedEarly { break }

                let sepStart = cursor
                var sepEnd = cursor
                while sepEnd < items.count, items[sepEnd].depth == 0, items[sepEnd].kind == .thinking {
                    sepEnd += 1
                }
                guard sepEnd > sepStart, sepEnd < items.count,
                      !listedEdits.contains(items[sepEnd].id),
                      parseWorkUnit(at: sepEnd, in: items, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap) != nil
                else {
                    break
                }
                separators.append(sepStart..<sepEnd)
                cursor = sepEnd
            }

            guard !subStretches.isEmpty else {
                out.append(items[i])
                i += 1
                continue
            }
            i = cursor

            let stretchAutoMatches = subStretches.contains { sub in
                sub.units.contains { unit in
                    unit.entries.contains { expansion.matches($0.toolName) }
                }
            }

            for (subIdx, sub) in subStretches.enumerated() {
                if subIdx > 0 {
                    out.append(contentsOf: items[separators[subIdx - 1]])
                }
                var remainingUnits = sub.units[...]
                var subStart = sub.start
                while !remainingUnits.isEmpty {
                    var units = Array(remainingUnits)
                    var subEnd = sub.end
                    var nextRemaining: ArraySlice<WorkUnit> = []

                    let initialNoteCount = units.reduce(0) { $0 + ($1.isNote ? 1 : 0) }
                    let initialEntries = units.flatMap(\.entries)
                    guard initialNoteCount > 0, !initialEntries.isEmpty else {
                        out.append(contentsOf: items[subStart..<subEnd])
                        break
                    }

                    let workGroupID = "\(workGroupIDPrefix)\(workGroupAnchorID(for: units[0]))"
                    let isExpanded = expandedGroupIDs.contains(workGroupID)
                        || expansion.opens(workGroupID, when: stretchAutoMatches)

                    var extractedHeldTrailing: [TranscriptItem] = []
                    if !isExpanded, !heldOpenIDs.isEmpty {
                        for (splitIdx, unit) in units.enumerated() {
                            if let split = splitExpandedInnerUnitAtHeldOpen(unit, heldOpenIDs: heldOpenIDs) {
                                var prefixUnits = Array(units[..<splitIdx])
                                if let keptUnit = split.keptUnit {
                                    prefixUnits.append(keptUnit)
                                }
                                let prefixNotes = prefixUnits.reduce(0) { $0 + ($1.isNote ? 1 : 0) }
                                let prefixEntries = prefixUnits.flatMap(\.entries)
                                subEnd = unit.endIndex
                                nextRemaining = remainingUnits.dropFirst(splitIdx + 1)
                                guard prefixNotes > 0, !prefixEntries.isEmpty else {
                                    out.append(contentsOf: items[subStart..<subEnd])
                                    units.removeAll()
                                    break
                                }
                                units = prefixUnits
                                extractedHeldTrailing = split.extracted
                                break
                            }
                        }
                        if units.isEmpty {
                            remainingUnits = nextRemaining
                            subStart = subEnd
                            continue
                        }
                    }

                    let noteCount = units.reduce(0) { $0 + ($1.isNote ? 1 : 0) }
                    let entries = units.flatMap(\.entries)
                    let trailingActive = extractedHeldTrailing.isEmpty ? (units.last?.trailingActive ?? []) : extractedHeldTrailing
                    let lastSettledItem = units.last?.items.last
                    let trailingSpacing: CGFloat = (!isExpanded && units.last?.isNote == true)
                        ? Narration.collapsedSpacingAfter
                        : (lastSettledItem?.spacingAfter ?? 6)
                    let nextIsToolLike: Bool = {
                        guard !trailingActive.isEmpty || (subEnd < items.count && items[subEnd].depth == 0) else { return false }
                        if !trailingActive.isEmpty { return true }
                        switch items[subEnd].kind {
                        case .tool, .diff: return true
                        default: return false
                        }
                    }()
                    let headerSpacing: CGFloat = isExpanded ? 4 : (nextIsToolLike ? 5 : trailingSpacing)
                    // When all of a work group's tools come from one inner tool group, that inner
                    // pill would only repeat the outer summary and add a redundant nesting level.
                    let toolUnitCount = units.reduce(0) { $0 + ($1.isNote ? 0 : 1) }
                    let inlineSingleToolGroup = toolUnitCount == 1
                    let workSteps: [ToolGroupPayload.WorkStep] = units.flatMap { unit in
                        if inlineSingleToolGroup, case .toolGroup = unit.step {
                            return unit.entries.map(ToolGroupPayload.WorkStep.entry)
                        }
                        return [unit.step]
                    }

                    let payload = ToolGroupPayload(
                        entries: entries,
                        isExpanded: isExpanded,
                        absorbPulse: absorbPulses[workGroupID] ?? 0,
                        noteCount: noteCount,
                        workSteps: workSteps)
                    out.append(TranscriptItem(
                        id: workGroupID,
                        payload: .toolGroup(payload),
                        spacingAfter: headerSpacing,
                        revision: 0,
                        depth: 0))

                    if !isExpanded {
                        for entry in entries {
                            newGroupMap[entry.id] = workGroupID
                        }
                        for unit in units where unit.isNote {
                            let noteID = unit.step.id
                            newGroupMap[noteID] = workGroupID
                            for rawID in rawIDsByNarrationID[noteID] ?? [] {
                                newGroupMap[rawID] = workGroupID
                            }
                        }
                        for child in trailingActive {
                            newGroupMap.removeValue(forKey: child.id)
                            out.append(child.withDepth(max(0, child.depth - 1)))
                        }
                    } else {
                        // The work group header already summarizes its tool groups, so show
                        // their rows directly under it rather than a second header.
                        func flattenedRows(_ unit: WorkUnit) -> [TranscriptItem]? {
                            guard case .toolGroup = unit.step else { return nil }
                            // An expanded group's children already sit one level under its header.
                            let rows = unit.isExpandedToolGroup
                                ? Array(unit.items.dropFirst())
                                : (toolGroupBodies[unit.step.id] ?? [])
                            return rows.isEmpty ? nil : rows
                        }
                        // A flattened pill puts its lifted rows back in place; skip their own units.
                        let flattenedIDs = Set(units.flatMap { flattenedRows($0)?.map(\.id) ?? [] })
                        let shownUnits = liftedIDs.isEmpty ? units : units.filter { unit in
                            flattenedRows(unit) != nil || !unit.items.allSatisfy { flattenedIDs.contains($0.id) }
                        }
                        var lastUnitFlattened = false
                        for (unitIdx, unit) in shownUnits.enumerated() {
                            let isLastUnit = (unitIdx == shownUnits.count - 1) && trailingActive.isEmpty
                            let flattened = flattenedRows(unit)
                            let rows = flattened ?? unit.items.map { $0.withDepth($0.depth + 1) }
                            if flattened != nil {
                                for entry in unit.entries { newGroupMap[entry.id] = workGroupID }
                            }
                            lastUnitFlattened = flattened != nil && unit.isExpandedToolGroup
                            let isGroupBody = flattened != nil || unit.isExpandedToolGroup
                            for (itemIdx, row) in rows.enumerated() {
                                let isLastItemInUnit = (itemIdx == rows.count - 1)
                                if isLastUnit && isLastItemInUnit {
                                    out.append(row.withSpacingAfter(trailingSpacing))
                                } else if isGroupBody && isLastItemInUnit && unit.trailingActive.isEmpty {
                                    out.append(row.withSpacingAfter(max(row.spacingAfter, 6)))
                                } else {
                                    out.append(row)
                                }
                            }
                        }
                        // Active rows trailing a flattened group sit beside its children.
                        let activeShift = lastUnitFlattened ? 0 : 1
                        for child in trailingActive {
                            out.append(child.withDepth(child.depth + activeShift))
                        }
                    }

                    remainingUnits = nextRemaining
                    subStart = subEnd
                }
            }
        }

        return (out, newGroupMap)
    }

    /// Emit one nested group for a parent's `children`, showing 1 live preview line while
    /// active and collapsing to a single summary line once settled, followed by the children
    /// themselves while the user has it expanded.
    private static func appendNestedWindow(
        children: ArraySlice<TranscriptItem>,
        depth: Int,
        parentIsActive: Bool,
        expandedGroupIDs: Set<String>,
        into out: inout [TranscriptItem],
        groupMap: inout [String: String]
    ) {
        guard let first = children.first else { return }
        // Keyed by the first child, which never changes: later children insert after it.
        let groupID = "tool-group-\(first.id)"
        var entries: [ToolGroupEntry] = []
        var others: [TranscriptItem] = []
        for child in children {
            switch child.payload {
            case .tool(let call, _):
                entries.append(ToolGroupEntry(id: child.id, content: .tool(call), depth: child.depth))
            case .diff(let diff, _):
                entries.append(ToolGroupEntry(id: child.id, content: .diff(diff), depth: child.depth))
            default:
                // Only calls nest today; anything else keeps its own row after the window.
                others.append(child)
                continue
            }
            groupMap[child.id] = groupID
        }
        let trailingSpacing = max(children.last?.spacingAfter ?? 6, 6)
        let isExpanded = expandedGroupIDs.contains(groupID)
        let activeWindowRows = (parentIsActive || entries.contains(where: \.isRunning)) ? nestedWindowRows : 0
        if !entries.isEmpty {
            out.append(TranscriptItem(
                id: groupID,
                payload: .toolGroup(ToolGroupPayload(
                    entries: entries,
                    isExpanded: isExpanded,
                    windowRows: activeWindowRows)),
                spacingAfter: isExpanded ? 4 : trailingSpacing,
                revision: 0,
                depth: depth))
        }
        if isExpanded {
            let lastID = entries.last?.id
            for child in children where groupMap[child.id] == groupID {
                out.append(TranscriptItem(
                    id: child.id,
                    payload: child.payload,
                    spacingAfter: child.id == lastID ? trailingSpacing : 4,
                    revision: child.revision,
                    depth: child.depth + 1))
            }
        }
        out.append(contentsOf: others)
    }
}

// MARK: - Sections

extension ToolGrouper {
    /// Prefix of a sectioned stretch's rollup row. It extends `workGroupIDPrefix`, so
    /// everything that knows a collapsed work group hides its rows treats this one alike.
    static let digestIDPrefix = workGroupIDPrefix + "digest-"

    /// Runs of tools a stretch must have, split apart by background commands and
    /// sub-agents, before it is sectioned. Below this the rows read fine in order, and
    /// headings would only add height.
    static let sectionChunkFloor = 3

    /// The most settled commands a `Commands` section lists. Past this they fold into the
    /// heading, which becomes a row that opens: a turn that ran a dozen commands would
    /// otherwise push everything else off the screen with rows nobody is waiting on.
    static let sectionListLimit = 3

    /// Prefix of a folded `Commands` section's row. Like `digestIDPrefix` it extends
    /// `workGroupIDPrefix`, so its hidden rows are found and revealed the same way.
    static let commandSectionIDPrefix = workGroupIDPrefix + "commands-"
    /// Prefix of the plain heading over a listed `Commands` section.
    static let commandHeadingIDPrefix = "section-commands-"

    /// The heading a folded section's row (`commandSectionIDPrefix`) stands in for.
    static func commandHeadingID(forSectionID sectionID: String) -> String {
        commandHeadingIDPrefix + sectionID.dropFirst(commandSectionIDPrefix.count)
    }

    static let commandSectionTitle = "Commands"
    static let agentSectionTitle = "Sub-agents"
    /// Prefix of the row sub-agents delegated together share (`isAgentReceipt`).
    static let agentReceiptIDPrefix = "agents-"
    /// What joins a heading's title and counts, as in every row's summary.
    static let headingSeparator = " · "
    /// Room above a section heading that follows another section's rows.
    static let sectionGap: CGFloat = 10
    /// A heading sits closer to its own rows than to whatever is above it.
    static let headingSpacingAfter: CGFloat = 2

    private enum StretchRole: Equatable {
        /// A settled background command, or a settled sub-agent: filed in its section.
        case command, agent
        /// Settled tools, edits, groups and notes: folded into the stretch's rollup.
        case step
        /// Anything still running (or held in its running look): kept below, in order.
        /// `listed` is true for running background commands and sub-agents (which separate
        /// step chunks and file into a section when settled) and false for transient regular
        /// tools/workflows (which fold into steps when settled and must not split chunks).
        case live(listed: Bool)
    }

    private struct StretchBlock {
        let role: StretchRole
        /// The top-level row and everything nested under it.
        let rows: Range<Int>
    }

    private static func isLive(_ item: TranscriptItem, heldOpenIDs: Set<String>) -> Bool {
        if isActive(item) || heldOpenIDs.contains(item.id) { return true }
        if case .toolGroup(let group) = item.payload { return group.runningCount > 0 }
        return false
    }

    /// The block of work starting at `index`, or nil when that row ends a stretch (prose,
    /// a prompt, thinking).
    private static func stretchBlock(
        at index: Int,
        in items: [TranscriptItem],
        heldOpenIDs: Set<String>,
        narrationMap: [String: String]
    ) -> StretchBlock? {
        let head = items[index]
        guard head.depth == 0 else { return nil }
        var end = index + 1
        while end < items.count, items[end].depth > 0 { end += 1 }
        let role: StretchRole
        switch head.payload {
        case .narration:
            // An opened note's own rows follow it at the top level.
            while end < items.count, narrationMap[items[end].id] == head.id { end += 1 }
            role = .step
        case .toolGroup(let group):
            guard !group.isNestedGroup else { return nil }
            // Its line stays where it is, whether its agents are running or done.
            role = group.isAgentReceipt ? .live(listed: true) : .step
        case .tool(let call, _) where call.isDelegate:
            role = call.isRunning || (call.nestedSummary?.runningCount ?? 0) > 0 ? .live(listed: true) : .agent
        case .tool(let call, _) where call.isBackgroundJob:
            // Held: settled, but joining its folded section now would take its row from
            // the reader, so it keeps its place below as if still running.
            role = call.isRunning || heldOpenIDs.contains(head.id) ? .live(listed: true) : .command
        case .tool, .diff:
            role = items[index..<end].contains { isLive($0, heldOpenIDs: heldOpenIDs) } ? .live(listed: false) : .step
        default:
            return nil
        }
        return StretchBlock(role: role, rows: index..<end)
    }

    /// The ID a stretch's rollup and headings hang off: its first block's first
    /// row, which stays the same whether that row starts live or settles and folds into a group.
    private static func stretchAnchorID(for head: TranscriptItem) -> String {
        guard case .toolGroup(let group) = head.payload else { return head.id }
        let first = group.isWorkGroup ? (group.workSteps.first?.id ?? head.id) : head.id
        let toolGroupPrefix = "tool-group-"
        return first.hasPrefix(toolGroupPrefix) ? String(first.dropFirst(toolGroupPrefix.count)) : first
    }

    /// A section heading's pieces: its title, then how its rows ended.
    static func sectionHeadingParts(_ title: String, _ counts: [(Int, String)]) -> [String] {
        [title] + counts.compactMap { count, label in count > 0 ? "\(count) \(label)" : nil }
    }

    static func sectionHeading(_ title: String, _ counts: [(Int, String)]) -> String {
        sectionHeadingParts(title, counts).joined(separator: headingSeparator)
    }

    /// The line marking, in an expanded rollup's timeline, where a command or sub-agent
    /// listed in the sections ran.
    static func timelineMarkerText(for call: PeekToolCall) -> String {
        if call.isDelegate { return "Sub-agent · \(call.delegateTitle)" }
        let line = call.collapsedSummaryText.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? call.spokenDisplayName : "$ \(line)"
    }

    private static func needsSections(_ blocks: [StretchBlock]) -> Bool {
        var chunks = 0
        var previousWasStep = false
        var hasListed = false
        for block in blocks {
            switch block.role {
            case .step:
                if !previousWasStep { chunks += 1 }
                previousWasStep = true
            case .command, .agent, .live(listed: true):
                hasListed = true
                previousWasStep = false
            case .live(listed: false):
                break
            }
        }
        return hasListed && chunks >= sectionChunkFloor
    }

    private static func isEdit(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .diff: return true
        case .tool(let call, _): return AutoExpand.category(call.name) == .edits
        default: return false
        }
    }

    private static func sectionEditIDs(
        in items: [TranscriptItem], heldOpenIDs: Set<String>, narrationMap: [String: String]
    ) -> Set<String> {
        guard items.contains(where: { $0.depth == 0 && isEdit($0) }) else { return [] }
        var ids = Set<String>()
        var i = 0
        while i < items.count {
            var blocks: [StretchBlock] = []
            while i < items.count, let block = stretchBlock(
                at: i, in: items, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap)
            {
                blocks.append(block)
                i = block.rows.upperBound
            }
            if needsSections(blocks) {
                for block in blocks where block.role == .step && block.rows.count == 1 {
                    let head = items[block.rows.lowerBound]
                    if isEdit(head) { ids.insert(head.id) }
                }
            }
            i += 1
        }
        return ids
    }

    /// Reorganize each long stretch of work into sections, so the rows a reader follows
    /// stop alternating with the pills between them.
    ///
    /// A stretch is the top-level tool rows between two pieces of prose. Its background
    /// commands and sub-agents each break the tools around them into a separate pill, so a
    /// long one reads as stripes. Once it has `sectionChunkFloor` such pills it becomes:
    /// the settled commands under one heading, the settled sub-agents under another, one
    /// rollup for every pill, then whatever is still running, in the order it started.
    /// Expanding the rollup shows the stretch in order again, with a marker where each
    /// command and sub-agent ran.
    ///
    /// A `Commands` section lists up to `sectionListLimit` commands. Past that the heading
    /// becomes a row holding them all (`isCommandSection`), which opens like any group, so
    /// a turn's finished commands cost one line. Sub-agents are always listed.
    ///
    /// Rows only move within their own stretch. Moving a settled row from the running tail
    /// into a listed section leaves the stretch's height alone; adding a section's first
    /// heading (or a marker inside an expanded rollup) only grows the stretch downward, so
    /// visible prose below never moves upward. Folding a section does shorten the stretch,
    /// so the document names in `listedSectionIDs` the sections that stay a list for now
    /// (`TranscriptFolding.projectHoldingCommandSections`).
    static func sectionStretches(
        items: [TranscriptItem],
        rawItems: [TranscriptItem] = [],
        expandedGroupIDs: Set<String>,
        absorbPulses: [String: UInt64],
        heldOpenIDs: Set<String>,
        narrationMap: [String: String],
        groupMap: [String: String],
        expansion: GroupExpansion = .init(),
        listedSectionIDs: Set<String> = []
    ) -> (items: [TranscriptItem], groupMap: [String: String]) {
        guard items.count >= sectionChunkFloor else { return (items, groupMap) }
        var rawItemByIDCache: [String: TranscriptItem]?
        func rawItem(for id: String) -> TranscriptItem? {
            if rawItemByIDCache == nil {
                rawItemByIDCache = Dictionary(rawItems.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            }
            return rawItemByIDCache?[id]
        }

        // Built only once a stretch is sectioned; most transcripts pass through untouched.
        var out: [TranscriptItem]?
        /// Hidden row ID to the collapsed rollup standing in for it.
        var hiddenIn: [String: String] = [:]
        /// Live rows lifted out of a hidden block: they are their own rows again.
        var lifted: Set<String> = []

        struct SectionSubStretch {
            let range: Range<Int>
            let blocks: [StretchBlock]
        }

        var index = 0
        while index < items.count {
            var subStretches: [SectionSubStretch] = []
            var separators: [Range<Int>] = []
            var cursor = index
            while cursor < items.count {
                let subStart = cursor
                var blocks: [StretchBlock] = []
                while cursor < items.count,
                      let block = stretchBlock(
                        at: cursor, in: items, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap)
                {
                    blocks.append(block)
                    cursor = block.rows.upperBound
                }
                guard !blocks.isEmpty else { break }
                subStretches.append(SectionSubStretch(range: subStart..<cursor, blocks: blocks))

                let sepStart = cursor
                var sepEnd = cursor
                while sepEnd < items.count, items[sepEnd].depth == 0, items[sepEnd].kind == .thinking {
                    sepEnd += 1
                }
                guard sepEnd > sepStart, sepEnd < items.count,
                      stretchBlock(at: sepEnd, in: items, heldOpenIDs: heldOpenIDs, narrationMap: narrationMap) != nil
                else {
                    break
                }
                separators.append(sepStart..<sepEnd)
                cursor = sepEnd
            }

            guard !subStretches.isEmpty else {
                out?.append(items[index])
                index += 1
                continue
            }
            index = cursor

            let stretchDigestAutoMatches = subStretches.contains { sub in
                sub.blocks.contains { block in
                    guard block.role == .step else { return false }
                    if block.rows.count == 1 && isEdit(items[block.rows.lowerBound]) {
                        return false
                    }
                    return expansion.matches(items[block.rows.lowerBound])
                }
            }

            for (subIdx, sub) in subStretches.enumerated() {
                if subIdx > 0 {
                    out?.append(contentsOf: items[separators[subIdx - 1]])
                }
                let blocks = sub.blocks
                let stretch = sub.range

                guard needsSections(blocks),
                      let anchorBlock = blocks.first
                else {
                    out?.append(contentsOf: items[stretch])
                    continue
                }

                let anchorID = stretchAnchorID(for: items[anchorBlock.rows.lowerBound])
                let digestID = digestIDPrefix + anchorID
                let edits = blocks.filter {
                    $0.role == .step && $0.rows.count == 1 && isEdit(items[$0.rows.lowerBound])
                }
                let editIDs = Set(edits.map { $0.rows.lowerBound })
                let isExpanded = expandedGroupIDs.contains(digestID)
                    || expansion.opens(digestID, when: stretchDigestAutoMatches)
                let trailingSpacing = items[stretch.upperBound - 1].spacingAfter

                func toolCall(of block: StretchBlock) -> PeekToolCall? {
                    if case .tool(let call, _) = items[block.rows.lowerBound].payload { return call }
                    return nil
                }

                // Collect running/held-open rows first so any row lifted out of an expanded inner
                // group is omitted from the collapsed rollup's count and summary.
                var tail: [TranscriptItem] = []
                var stretchLifted: Set<String> = []
                for block in blocks {
                    switch block.role {
                    case .live:
                        tail.append(contentsOf: items[block.rows])
                    case .step where !isExpanded:
                        // A hidden block can hold a live row (a call running under a group the
                        // reader opened): it surfaces, with what nests under it.
                        var row = block.rows.lowerBound + 1
                        while row < block.rows.upperBound {
                            let item = items[row]
                            guard item.kind == .tool || item.kind == .diff,
                                  isLive(item, heldOpenIDs: heldOpenIDs)
                            else {
                                row += 1
                                continue
                            }
                            var end = row + 1
                            while end < block.rows.upperBound, items[end].depth > item.depth { end += 1 }
                            for nested in row..<end {
                                stretchLifted.insert(items[nested].id)
                                tail.append(items[nested].withDepth(items[nested].depth - item.depth))
                            }
                            row = end
                        }
                    default:
                        break
                    }
                }

                var entries: [ToolGroupEntry] = []
                var steps: [ToolGroupPayload.WorkStep] = []
                var noteCount = 0
                var commands: [StretchBlock] = []
                var agents: [StretchBlock] = []
                for block in blocks where !editIDs.contains(block.rows.lowerBound) {
                    let head = items[block.rows.lowerBound]
                    switch (block.role, head.payload) {
                    case (.step, .toolGroup(let group)):
                        let keptEntries = stretchLifted.isEmpty
                            ? group.entries
                            : group.entries.filter { !stretchLifted.contains($0.id) }
                        entries.append(contentsOf: keptEntries)
                        noteCount += group.noteCount
                        if keptEntries.count == group.entries.count {
                            steps.append(.toolGroup(
                                id: head.id,
                                summary: group.plainSummaryText,
                                elapsed: group.formattedTotalElapsed,
                                failedCount: group.failedCount,
                                succeededCount: group.succeededCount))
                        } else if !keptEntries.isEmpty || group.noteCount > 0 {
                            let filtered = ToolGroupPayload(
                                entries: keptEntries, isExpanded: false, noteCount: group.noteCount)
                            steps.append(.toolGroup(
                                id: head.id,
                                summary: filtered.plainSummaryText,
                                elapsed: filtered.formattedTotalElapsed,
                                failedCount: filtered.failedCount,
                                succeededCount: filtered.succeededCount))
                        }
                    case (.step, .tool(let call, _)):
                        guard !stretchLifted.contains(head.id) else { break }
                        let entry = ToolGroupEntry(id: head.id, content: .tool(call), depth: 0)
                        entries.append(entry)
                        steps.append(.entry(entry))
                    case (.step, .diff(let diff, _)):
                        guard !stretchLifted.contains(head.id) else { break }
                        let entry = ToolGroupEntry(id: head.id, content: .diff(diff), depth: 0)
                        entries.append(entry)
                        steps.append(.entry(entry))
                    case (.step, .narration(let note)):
                        noteCount += 1
                        steps.append(.note(
                            id: head.id, excerpt: note.excerpt, referenceDefinitions: note.referenceDefinitions))
                    case (.command, .tool(let call, _)):
                        commands.append(block)
                        steps.append(.marker(ToolGroupEntry(id: head.id, content: .tool(call), depth: 0)))
                    case (.agent, .tool(let call, _)):
                        agents.append(block)
                        steps.append(.marker(ToolGroupEntry(id: head.id, content: .tool(call), depth: 0)))
                    default:
                        break
                    }
                }

                // A narration-only stretch (no regular tool calls to fold) reads better in order.
                guard !entries.isEmpty || !edits.isEmpty else {
                    out?.append(contentsOf: items[stretch])
                    continue
                }

                // Taken out of `out` while it grows, so appending never copies the whole list.
                var result = out ?? Array(items[..<stretch.lowerBound])
                out = nil
                lifted.formUnion(stretchLifted)

                /// A section's row, spaced as a row in a list whatever used to follow it.
                func appendListed(_ block: StretchBlock) {
                    result.append(contentsOf: items[block.rows])
                    result[result.count - 1] = result[result.count - 1].withSpacingAfter(5)
                }
                let commandSectionID = commandSectionIDPrefix + anchorID
                let commandsExpanded = expandedGroupIDs.contains(commandSectionID)
                    || expansion.opens(commandSectionID, when: expansion.automatic.contains(.shells))
                if commands.count > sectionListLimit, commandsExpanded || !listedSectionIDs.contains(commandSectionID) {
                    // Too many to list: the heading becomes a row holding them.
                    result.append(TranscriptItem(
                        id: commandSectionID,
                        payload: .toolGroup(ToolGroupPayload(
                            entries: commands.compactMap { block in
                                toolCall(of: block).map {
                                    ToolGroupEntry(id: items[block.rows.lowerBound].id, content: .tool($0), depth: 0)
                                }
                            },
                            isExpanded: commandsExpanded,
                            absorbPulse: absorbPulses[commandSectionID] ?? 0,
                            isCommandSection: true)),
                        spacingAfter: commandsExpanded ? 4 : 5,
                        revision: 0,
                        depth: 0))
                    for block in commands {
                        for row in block.rows {
                            if commandsExpanded {
                                result.append(items[row].withDepth(items[row].depth + 1).withSpacingAfter(4))
                            } else {
                                hiddenIn[items[row].id] = commandSectionID
                            }
                        }
                    }
                    if commandsExpanded {
                        result[result.count - 1] = result[result.count - 1].withSpacingAfter(5)
                    }
                } else if !commands.isEmpty {
                    let failed = commands.filter { block in
                        toolCall(of: block)?.failedAsCommand ?? false
                    }.count
                    result.append(TranscriptItem(
                        id: commandHeadingIDPrefix + anchorID,
                        payload: .note(
                            text: sectionHeading(
                                commandSectionTitle, [(commands.count - failed, "completed"), (failed, "failed")]),
                            tone: .commandHeading),
                        spacingAfter: headingSpacingAfter))
                    for block in commands { appendListed(block) }
                }
                if !agents.isEmpty {
                    if !commands.isEmpty {
                        result[result.count - 1] = result[result.count - 1].withSpacingAfter(sectionGap)
                    }
                    let incomplete = agents.filter { toolCall(of: $0)?.failed ?? false }.count
                    result.append(TranscriptItem(
                        id: "section-agents-\(anchorID)",
                        payload: .note(
                            text: sectionHeading(
                                agentSectionTitle, [(agents.count - incomplete, "completed"), (incomplete, "incomplete")]),
                            tone: .agentHeading),
                        spacingAfter: headingSpacingAfter))
                    for block in agents { appendListed(block) }
                }

                if !edits.isEmpty {
                    if !commands.isEmpty || !agents.isEmpty {
                        result[result.count - 1] = result[result.count - 1].withSpacingAfter(sectionGap)
                    }
                    let id = "section-edits-" + anchorID
                    let open = expandedGroupIDs.contains(id)
                        || expansion.opens(id, when: expansion.automatic.contains(.edits))
                    let changes = edits.compactMap { block -> ToolGroupEntry? in
                        let head = items[block.rows.lowerBound]
                        switch head.payload {
                        case .diff(let diff, _): return .init(id: head.id, content: .diff(diff), depth: 0)
                        case .tool(let call, _): return .init(id: head.id, content: .tool(call), depth: 0)
                        default: return nil
                        }
                    }
                    result.append(TranscriptItem(
                        id: id, payload: .toolGroup(.init(entries: changes, isExpanded: open, isEditSection: true)),
                        spacingAfter: open ? 4 : 5))
                    for block in edits {
                        let head = items[block.rows.lowerBound]
                        if open { result.append(head.withDepth(1).withSpacingAfter(4)) }
                        else { hiddenIn[head.id] = id }
                    }
                }
                if !entries.isEmpty || noteCount > 0 {
                    let digestStepBlocks = blocks.filter {
                        $0.role == .step && !editIDs.contains($0.rows.lowerBound)
                    }
                    let inlineSingleDigestGroup: Bool = {
                        guard digestStepBlocks.count == 1,
                              case .toolGroup(let group) = items[digestStepBlocks[0].rows.lowerBound].payload,
                              !group.isWorkGroup
                        else { return false }
                        return group.isExpanded || entries.allSatisfy { rawItem(for: $0.id) != nil }
                    }()
                    let finalSteps: [ToolGroupPayload.WorkStep]
                    if inlineSingleDigestGroup {
                        finalSteps = steps.flatMap { step -> [ToolGroupPayload.WorkStep] in
                            if case .toolGroup = step {
                                return entries.map(ToolGroupPayload.WorkStep.entry)
                            }
                            return [step]
                        }
                    } else {
                        finalSteps = steps
                    }
                    result.append(TranscriptItem(
                        id: digestID,
                        payload: .toolGroup(ToolGroupPayload(
                            entries: entries,
                            isExpanded: isExpanded,
                            absorbPulse: absorbPulses[digestID] ?? 0,
                            noteCount: noteCount,
                            workSteps: finalSteps,
                            isDigest: true)),
                        spacingAfter: isExpanded ? 4 : 5,
                        revision: 0,
                        depth: 0))

                    for block in blocks where !editIDs.contains(block.rows.lowerBound) {
                        switch block.role {
                        case .step where isExpanded:
                            if inlineSingleDigestGroup,
                               case .toolGroup(let group) = items[block.rows.lowerBound].payload
                            {
                                let children: [TranscriptItem]
                                if group.isExpanded {
                                    children = items[(block.rows.lowerBound + 1)..<block.rows.upperBound]
                                        .filter { !stretchLifted.contains($0.id) }
                                        .map { $0.withSpacingAfter(4) }
                                } else {
                                    children = entries.compactMap { entry in
                                        rawItem(for: entry.id)?.withDepth(1).withSpacingAfter(4)
                                    }
                                }
                                for child in children {
                                    result.append(child)
                                }
                                for entry in entries {
                                    hiddenIn[entry.id] = digestID
                                }
                            } else {
                                for row in block.rows { result.append(items[row].withDepth(items[row].depth + 1)) }
                            }
                        case .step:
                            for row in block.rows where !lifted.contains(items[row].id) {
                                hiddenIn[items[row].id] = digestID
                            }
                        case .command where isExpanded, .agent where isExpanded:
                            guard let marked = toolCall(of: block) else { continue }
                            result.append(TranscriptItem(
                                id: "marker-\(items[block.rows.lowerBound].id)",
                                payload: .note(text: timelineMarkerText(for: marked), tone: .timelineMarker),
                                spacingAfter: 4,
                                depth: 1))
                        default:
                            break
                        }
                    }
                }
                result.append(contentsOf: tail)
                result[result.count - 1] = result[result.count - 1].withSpacingAfter(trailingSpacing)
                out = result
            }
        }

        guard let out else { return (items, groupMap) }
        guard !hiddenIn.isEmpty else { return (out, groupMap) }
        var newGroupMap = groupMap
        for (rawID, ownerID) in groupMap {
            if let digestID = hiddenIn[ownerID] { newGroupMap[rawID] = digestID }
        }
        for (rawID, noteID) in narrationMap {
            if let digestID = hiddenIn[noteID] { newGroupMap[rawID] = digestID }
        }
        for (hiddenID, digestID) in hiddenIn {
            newGroupMap[hiddenID] = digestID
        }
        for id in lifted {
            newGroupMap.removeValue(forKey: id)
        }
        return (out, newGroupMap)
    }
}
