import AppKit
import Combine
import Foundation

/// pcode's `show_thinking` preference as Pcode.app's transcript reads it: `off` hides
/// thinking rows, and any other mode (`scrollback`, or the terminal-only `activity-panel`)
/// shows them. A live session's host reports its own mode; this covers everything else.
enum PCodeThinkingVisibility {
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
        in directory: URL = PCodeSessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) },
        defaultVisibility: () -> Bool = loadDefaultFromPreferences
    ) -> Bool {
        let target = PCodeSessionInfo.liveHostTarget(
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
        let url = PCodePreferences.url()
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = json["show_thinking"] as? String
        else { return true }
        return isShown(mode: mode)
    }
}

/// App-owned transcript presentation preferences (persisted in `UserDefaults`).
final class PCodeTranscriptPreferences: ObservableObject {
    static let shared = PCodeTranscriptPreferences()

    private enum Keys {
        static let groupTools = "PCodeTranscriptGroupTools"
        static let promptStyle = "PCodeTranscriptPromptStyle"
    }

    private let defaults: UserDefaults

    /// When `true` (default), consecutive settled tool/edit calls fold into a single
    /// expandable summary pill above any currently running tools.
    @Published var groupTools: Bool {
        didSet {
            guard groupTools != oldValue else { return }
            defaults.set(groupTools, forKey: Keys.groupTools)
        }
    }

    /// How submitted prompts are framed in the transcript.
    @Published var promptStyle: PCodePromptStyle {
        didSet {
            guard promptStyle != oldValue else { return }
            defaults.set(promptStyle.rawValue, forKey: Keys.promptStyle)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Keys.groupTools) == nil {
            self.groupTools = true
        } else {
            self.groupTools = defaults.bool(forKey: Keys.groupTools)
        }
        self.promptStyle = defaults.string(forKey: Keys.promptStyle)
            .flatMap(PCodePromptStyle.init(rawValue:)) ?? .defaultStyle
    }
}

/// Framing for prompt rows (`PCodePromptRowView`).
enum PCodePromptStyle: String, CaseIterable, Identifiable {
    /// Right-aligned, content-hugging soft borderless pill.
    case rightPill
    /// Left-aligned, content-hugging soft borderless wash.
    case leftWash
    /// Full-bleed edge-to-edge subtle structural band with top/bottom hairlines.
    case band
    /// Slim left accent rail paired with slightly firmer prompt text.
    case bar

    var id: String { rawValue }

    /// Used until the user picks a style from the transcript menu.
    static let defaultStyle: PCodePromptStyle = .band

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
    func bodyWeight(base: PCodeTypography.Weight) -> NSFont.Weight? {
        guard self == .bar || self == .band else { return nil }
        switch base {
        case .regular: return .medium
        case .medium: return .semibold
        case .semibold: return .bold
        case .bold: return .heavy
        }
    }

    /// Cycling order for bare `/prompt-style`.
    static let cycleOrder: [PCodePromptStyle] = [.band, .leftWash, .rightPill, .bar]

    var next: PCodePromptStyle {
        let order = Self.cycleOrder
        guard let idx = order.firstIndex(of: self) else { return .band }
        return order[(idx + 1) % order.count]
    }
}

/// One settled tool or edit entry folded inside a `PCodeToolGroupPayload`.
struct PCodeToolGroupEntry: Equatable {
    enum Content: Equatable {
        case tool(PCodePeekToolCall)
        case diff(PCodeDiffPayload)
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

/// Aggregated payload for one collapsed/expanded run of consecutive settled tools & edits.
struct PCodeToolGroupPayload: Equatable {
    struct CategoryCount: Equatable {
        let key: String
        let singular: String
        let plural: String
        let count: Int

        var label: String {
            count == 1 ? singular : plural
        }
    }

    let entries: [PCodeToolGroupEntry]
    let isExpanded: Bool
    /// Incremented when a newly finished tool folds into this group live, driving the absorb pulse.
    let absorbPulse: UInt64
    /// Set for a nested-call group (a sub-agent's or workflow's calls under their parent):
    /// `1` while the parent or a nested call is active so the newest active call shows on a
    /// single steady line below the summary without bouncing rows underneath; `0` once settled
    /// so it collapses cleanly to a single-line group pill in scrollback.
    let windowRows: Int?

    init(entries: [PCodeToolGroupEntry], isExpanded: Bool, absorbPulse: UInt64 = 0, windowRows: Int? = nil) {
        self.entries = entries
        self.isExpanded = isExpanded
        self.absorbPulse = absorbPulse
        self.windowRows = windowRows
    }

    var isNestedGroup: Bool { windowRows != nil }

    var totalCount: Int { entries.count }

    var runningCount: Int {
        entries.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
    }

    /// The newest entries a collapsed nested group shows; empty when settled or expanded.
    /// When capped to 1 row, prefers the newest running call so parallel finished siblings
    /// never hide active work, falling back to the latest entry while the parent is running.
    var windowEntries: [PCodeToolGroupEntry] {
        guard let rows = windowRows, rows > 0, !isExpanded else { return [] }
        if rows == 1, let active = entries.last(where: \.isRunning) {
            return [active]
        }
        return Array(entries.suffix(rows))
    }

    var failedCount: Int {
        entries.reduce(0) { $0 + ($1.failed ? 1 : 0) }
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
        return PCodePeekToolCall.formatDuration(total)
    }

    /// Categories sorted by count descending, preserving first-seen order on ties.
    var categoryCounts: [CategoryCount] {
        var order: [String] = []
        var counts: [String: (singular: String, plural: String, total: Int)] = [:]
        for entry in entries {
            let cat = PCodeToolGrouper.categoryNames(for: entry.toolName)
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

    /// Plain-text summary used for accessibility, Find, copy, and height estimates.
    var plainSummaryText: String {
        let categories = categoryCounts
        var parts: [String] = []
        if categories.count == 1 {
            let cat = categories[0]
            parts.append("\(cat.count) \(cat.label)")
            if runningCount > 0 {
                parts.append("\(runningCount) running")
            }
        } else {
            parts.append(totalCount == 1 ? "1 tool" : "\(totalCount) tools")
            if runningCount > 0 {
                parts.append("\(runningCount) running")
            }
            for cat in categories {
                parts.append("\(cat.count) \(cat.label)")
            }
        }
        if failedCount > 0 {
            parts.append("\(failedCount) failed")
        }
        return parts.joined(separator: " · ")
    }
}

/// Pure projection engine that folds runs of consecutive settled tool/edit calls into
/// expandable `PCodeToolGroupPayload` rows while keeping active running tools visible below.
enum PCodeToolGrouper {
    struct Projection {
        let items: [PCodeTranscriptItem]
        /// Maps each folded raw item ID (e.g. `"call-123"`) to its owning `.toolGroup` item ID.
        let groupIDByRawItemID: [String: String]
    }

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

    static func isGroupable(_ item: PCodeTranscriptItem) -> Bool {
        switch item.payload {
        case .tool(let call, _):
            return !isDelegateTool(call.name) && !call.isBackgroundJob
        case .diff:
            return true
        default:
            return false
        }
    }

    static func isActive(_ item: PCodeTranscriptItem) -> Bool {
        switch item.payload {
        case .tool(let call, _):
            return call.isRunning
        case .diff(let diff, _):
            return diff.isPreview
        default:
            return false
        }
    }

    static func categoryNames(for toolName: String) -> (key: String, singular: String, plural: String) {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        case "write_plan":
            return ("plan", "plan", "plans")
        case "search_sessions", "read_session":
            return ("session", "session", "sessions")
        case "web_search":
            return ("web_search", "web search", "web searches")
        case "get_page", "fetch_url":
            return ("fetch", "fetch", "fetches")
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
    static func project(
        rawItems: [PCodeTranscriptItem],
        groupTools: Bool,
        hideThinking: Bool = false,
        expandedGroupIDs: Set<String>,
        absorbPulses: [String: UInt64],
        heldOpenIDs: Set<String> = []
    ) -> Projection {
        let rawItems = hideThinking ? rawItems.filter { $0.kind != .thinking } : rawItems
        guard groupTools else {
            return Projection(items: rawItems, groupIDByRawItemID: [:])
        }

        var out: [PCodeTranscriptItem] = []
        out.reserveCapacity(rawItems.count)
        var groupMap: [String: String] = [:]

        func canGroup(at index: Int) -> Bool {
            let candidate = rawItems[index]
            guard isGroupable(candidate) else { return false }
            // Any tool heading nested child calls (`depth > candidate.depth`) stays its own row
            // so its children are never orphaned beneath a collapsed group pill.
            if index + 1 < rawItems.count && rawItems[index + 1].depth > candidate.depth {
                return false
            }
            return true
        }

        var i = 0
        while i < rawItems.count {
            let item = rawItems[i]
            // A parent's nested calls (a sub-agent's, a workflow's) stream into one indented
            // group below it: 1 steady active line while working so rows underneath never
            // bounce per tool, collapsing to a single summary pill once the parent settles.
            if i + 1 < rawItems.count && rawItems[i + 1].depth > item.depth {
                let parentIsExpanded: Bool = {
                    if case .tool(_, let expanded) = item.payload { return expanded }
                    return false
                }()
                // Tuck a collapsed parent's nested group tightly underneath it so the pair
                // reads as one unit, separate from following siblings.
                out.append(item.withSpacingAfter(Self.parentSpacingAfter(isExpanded: parentIsExpanded)))
                let parentIsActive = isActive(item)
                i += 1
                let childStart = i
                while i < rawItems.count && rawItems[i].depth > item.depth {
                    i += 1
                }
                appendNestedWindow(
                    children: rawItems[childStart..<i],
                    depth: item.depth + 1,
                    parentIsActive: parentIsActive,
                    expandedGroupIDs: expandedGroupIDs,
                    into: &out,
                    groupMap: &groupMap)
                continue
            }
            guard canGroup(at: i) else {
                out.append(item)
                i += 1
                continue
            }

            let runDepth = item.depth
            let runStart = i
            while i < rawItems.count && canGroup(at: i) && rawItems[i].depth == runDepth {
                i += 1
            }
            let run = rawItems[runStart..<i]
            let trailingSpacing = run.last?.spacingAfter ?? 5
            let groupID = "tool-group-\(run[runStart].id)"
            let isExpanded = expandedGroupIDs.contains(groupID)

            var settled: [PCodeTranscriptItem] = []
            var active: [PCodeTranscriptItem] = []
            for r in run {
                // Once a group is expanded, its rows stay mounted in place at `depth + 1`,
                // so held-open settled rows belong in `settled` immediately rather than
                // lingering outside `payload.entries` until their hold timer expires.
                if isActive(r) || (!isExpanded && heldOpenIDs.contains(r.id)) {
                    active.append(r)
                } else {
                    settled.append(r)
                }
            }

            // Only active items (nothing finished yet): show full active cards as-is.
            if settled.isEmpty {
                out.append(contentsOf: active)
                continue
            }

            // Lone settled tool/edit: keep its own single line (even while another tool runs below).
            if settled.count == 1 {
                out.append(settled[0])
                out.append(contentsOf: active)
                continue
            }

            var entries: [PCodeToolGroupEntry] = []
            entries.reserveCapacity(settled.count)
            for s in settled {
                groupMap[s.id] = groupID
                switch s.payload {
                case .tool(let call, _):
                    entries.append(PCodeToolGroupEntry(id: s.id, content: .tool(call), depth: s.depth))
                case .diff(let diff, _):
                    entries.append(PCodeToolGroupEntry(id: s.id, content: .diff(diff), depth: s.depth))
                default:
                    break
                }
            }

            let pulse = absorbPulses[groupID] ?? 0
            let groupPayload = PCodeToolGroupPayload(
                entries: entries,
                isExpanded: isExpanded,
                absorbPulse: pulse)

            let groupSpacing: CGFloat
            if isExpanded {
                groupSpacing = 4
            } else if !active.isEmpty {
                groupSpacing = 5
            } else {
                groupSpacing = trailingSpacing
            }

            out.append(PCodeTranscriptItem(
                id: groupID,
                payload: .toolGroup(groupPayload),
                spacingAfter: groupSpacing,
                revision: 0,
                depth: runDepth))

            if isExpanded {
                for (idx, s) in settled.enumerated() {
                    let isLastInRun = (idx == settled.count - 1) && active.isEmpty
                    out.append(PCodeTranscriptItem(
                        id: s.id,
                        payload: s.payload,
                        spacingAfter: isLastInRun ? trailingSpacing : 4,
                        revision: s.revision,
                        depth: runDepth + 1))
                }
            }

            let activeDepth = isExpanded ? runDepth + 1 : runDepth
            for (idx, a) in active.enumerated() {
                let isLastInRun = (idx == active.count - 1)
                out.append(PCodeTranscriptItem(
                    id: a.id,
                    payload: a.payload,
                    spacingAfter: isLastInRun ? trailingSpacing : (isExpanded ? 4 : 5),
                    revision: a.revision,
                    depth: activeDepth))
            }
        }

        return Projection(items: out, groupIDByRawItemID: groupMap)
    }

    /// Emit one nested group for a parent's `children`, showing 1 live preview line while
    /// active and collapsing to a single summary line once settled, followed by the children
    /// themselves while the user has it expanded.
    private static func appendNestedWindow(
        children: ArraySlice<PCodeTranscriptItem>,
        depth: Int,
        parentIsActive: Bool,
        expandedGroupIDs: Set<String>,
        into out: inout [PCodeTranscriptItem],
        groupMap: inout [String: String]
    ) {
        guard let first = children.first else { return }
        // Keyed by the first child, which never changes: later children insert after it.
        let groupID = "tool-group-\(first.id)"
        var entries: [PCodeToolGroupEntry] = []
        var others: [PCodeTranscriptItem] = []
        for child in children {
            switch child.payload {
            case .tool(let call, _):
                entries.append(PCodeToolGroupEntry(id: child.id, content: .tool(call), depth: child.depth))
            case .diff(let diff, _):
                entries.append(PCodeToolGroupEntry(id: child.id, content: .diff(diff), depth: child.depth))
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
            out.append(PCodeTranscriptItem(
                id: groupID,
                payload: .toolGroup(PCodeToolGroupPayload(
                    entries: entries,
                    isExpanded: isExpanded,
                    windowRows: activeWindowRows)),
                spacingAfter: isExpanded ? 4 : trailingSpacing,
                revision: 0,
                depth: depth))
        }
        if isExpanded {
            let lastID = entries.last?.id
            for child in children where groupMap[child.id] != nil {
                out.append(PCodeTranscriptItem(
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
