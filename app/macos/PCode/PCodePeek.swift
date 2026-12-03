import AppKit
import SwiftUI

/// Which session or backlog task the Peek overlay is previewing.
struct PCodePeekTarget: Equatable {
    let sessionID: String?
    let title: String
    let subtitle: String?
    let directory: String
    let turnsHint: Int?
    let updatedDate: Date?
    let isOpen: Bool
    let paneID: UUID?
    let info: PCodeSessionInfo?
    var taskTarget: PCodeTaskEditTarget? = nil

    /// True when `paneID` or `sessionID` refers to the same session this target peeks.
    func matches(paneID otherPaneID: UUID?, sessionID otherSessionID: String?) -> Bool {
        guard taskTarget == nil else { return false }
        if let paneID, let otherPaneID, paneID == otherPaneID { return true }
        if let sessionID, !sessionID.isEmpty, let otherSessionID, !otherSessionID.isEmpty,
           sessionID == otherSessionID {
            return true
        }
        return false
    }

    static func task(_ task: PCodeTask, projectPath: String) -> PCodePeekTarget {
        PCodePeekTarget(
            sessionID: nil,
            title: task.title,
            subtitle: (projectPath as NSString).lastPathComponent,
            directory: projectPath,
            turnsHint: nil,
            updatedDate: PCodeTaskDateFormatter.parse(task.updatedAt) ?? PCodeTaskDateFormatter.parse(task.createdAt),
            isOpen: false,
            paneID: nil,
            info: nil,
            taskTarget: PCodeTaskEditTarget(projectPath: projectPath, task: task)
        )
    }

    static func == (lhs: PCodePeekTarget, rhs: PCodePeekTarget) -> Bool {
        if lhs.taskTarget != nil || rhs.taskTarget != nil {
            return lhs.taskTarget?.id == rhs.taskTarget?.id
        }
        if lhs.isOpen || rhs.isOpen {
            return lhs.isOpen == rhs.isOpen && lhs.paneID == rhs.paneID
        }
        return lhs.sessionID == rhs.sessionID
    }
}

/// One tool call (running or settled) summarized in a session transcript.
struct PCodePeekToolCall: Identifiable, Equatable {
    let id: Int
    let name: String
    let detail: String
    let failed: Bool
    let elapsedSeconds: Double?
    let command: String
    let output: String
    let isRunning: Bool
    let startedAt: Date?
    let isBackgroundJob: Bool
    /// The command's exit status, when its result reported one (`ToolSummary.exit_code`).
    /// `failed` stays the verdict; older transcripts carry no status (nil).
    let exitCode: Int?
    /// Optional human-readable purpose (`ToolStarted.purpose`, e.g. for `wait_for_job`).
    let purpose: String

    init(
        id: Int,
        name: String,
        detail: String,
        failed: Bool,
        elapsedSeconds: Double?,
        command: String,
        output: String = "",
        isRunning: Bool = false,
        startedAt: Date? = nil,
        isBackgroundJob: Bool = false,
        exitCode: Int? = nil,
        purpose: String = ""
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.failed = failed
        self.elapsedSeconds = elapsedSeconds
        self.command = command
        self.output = output
        self.isRunning = isRunning
        self.startedAt = startedAt
        self.isBackgroundJob = isBackgroundJob
        self.exitCode = exitCode
        self.purpose = purpose
    }

    /// Ran and exited non-zero in the ordinary way (grep found nothing, tests failed):
    /// settled, but neither a success nor a failure to run.
    var exitedNonZero: Bool { !failed && (exitCode ?? 0) != 0 }

    /// An `exit_code` field as decoded JSON: an integral number, never a bool
    /// (`NSNumber` bridging would otherwise read `true` as 1).
    static func exitCode(from value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(),
              abs(double) <= Double(Int32.max) else { return nil }
        return number.intValue
    }

    private static let commandExitedRegex = try? NSRegularExpression(
        pattern: #"^Command exited with code (-?\d+)\.?$"#
    )
    private static let jobExitMarkerRegex = try? NSRegularExpression(
        pattern: #"\[j\d+ · exit (-?\d+) · [^\]]*\]"#
    )

    /// Infers a structured exit code from command output when the event payload omitted `exit_code`.
    /// Matches ACP/Antigravity's `"Command exited with code <N>."` near the head/tail of output first,
    /// then host job markers `[jN · exit <N> · ...]` near the head/tail.
    static func inferredExitCode(fromOutput output: String?) -> Int? {
        guard let output, !output.isEmpty else { return nil }

        let nonEmptyLines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let candidates = Array(nonEmptyLines.prefix(6)) + Array(nonEmptyLines.suffix(6))

        if let regex = commandExitedRegex {
            for line in candidates {
                let ns = line as NSString
                if let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges > 1,
                   let code = Int(ns.substring(with: match.range(at: 1)))
                {
                    return code
                }
            }
        }

        if let regex = jobExitMarkerRegex {
            for line in candidates.reversed() {
                let ns = line as NSString
                if let last = regex.matches(in: line, range: NSRange(location: 0, length: ns.length)).last,
                   last.numberOfRanges > 1,
                   let code = Int(ns.substring(with: last.range(at: 1)))
                {
                    return code
                }
            }
        }
        return nil
    }

    /// Short inline tag identifying an async job wait (e.g. `"async · j2"`, `"async · j2 · exit 2"`).
    /// Sanitized to a single bounded line so multi-line errors cannot break a collapsed pill
    /// or overflow the expanded header's tap area.
    var asyncBadgeText: String? {
        guard isJobWait else { return nil }
        let firstLine = detail
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !firstLine.isEmpty else { return "async" }
        let capped = firstLine.count > 48 ? String(firstLine.prefix(48)) + "…" : firstLine
        return "async · \(capped)"
    }

    /// Purpose and command for a job wait, mirroring foreground `shell` rows (`"<purpose> · <command>"`).
    var jobSubjectText: String {
        if !purpose.isEmpty && !command.isEmpty {
            return "\(purpose) · \(command)"
        }
        return !purpose.isEmpty ? purpose : command
    }

    var summaryText: String {
        if isJobWait {
            let parts = [asyncBadgeText, jobSubjectText.isEmpty ? nil : jobSubjectText].compactMap { $0 }
            return parts.joined(separator: " · ")
        }
        if !detail.isEmpty { return detail }
        if !command.isEmpty { return command }
        return ""
    }

    /// A `delegate_task` call: its row holds a sub-agent's nested calls and its
    /// output is that sub-agent's Markdown report.
    var isDelegate: Bool { PCodeToolGrouper.isDelegateTool(name) }

    /// Human-friendly short label for a tool name (`read_file` -> `"read"`, `edit_file` -> `"edit"`,
    /// shell tools -> `"$"`). Shared by tool cards, diff rows, and nested group windows.
    static func friendlyToolName(for rawName: String, isShellLike: Bool = false) -> String {
        if PCodeToolGrouper.isDelegateTool(rawName) { return "Sub-agent" }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch lower {
        case "shell", "run_command", "bash", "wait_for_job": return "$"
        case "read_file", "read": return "read"
        case "edit_file", "edit": return "edit"
        case "write_file", "write", "create": return "write"
        case "search_files", "grep", "search": return "search"
        case "find_files", "list_files", "find": return "find"
        case "list_directory": return "list"
        case "create_directory": return "mkdir"
        case "file_info": return "file info"
        case "read_tool_result": return "read output"
        case "grep_tool_result": return "search output"
        case "run_code": return "run code"
        case "run_workflow": return "workflow"
        case "write_plan": return "plan"
        case "search_sessions": return "search sessions"
        case "read_session": return "read session"
        case "web_search": return "web search"
        case "get_page", "fetch_url": return "fetch"
        case "search_tools": return "search tools"
        case "start_command": return "start"
        case "check_command": return "check"
        case "stop_command", "stop_job": return "stop"
        case "job_output": return "job output"
        default:
            if isShellLike { return "$" }
            if trimmed.isEmpty { return rawName }
            let withoutMCP = lower.hasPrefix("mcp_") ? String(trimmed.dropFirst(4)) : trimmed
            return withoutMCP.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// The row's title: `"$"` for shell/job-wait calls, `"Sub-agent"` for delegates,
    /// and concise human-friendly labels (`read`, `edit`, `search`, …) for other tools.
    var displayName: String {
        Self.friendlyToolName(for: name, isShellLike: isShellLike)
    }

    /// Word-based label for contexts where `"$"` reads poorly (VoiceOver, tool count breakdowns).
    var spokenDisplayName: String {
        let label = displayName
        return label == "$" ? "shell" : label
    }

    /// A `wait_for_job` call: it streams a running job's output like a `shell` row.
    var isJobWait: Bool { name.lowercased() == "wait_for_job" }

    var isShellLike: Bool {
        if !command.isEmpty { return true }
        let lower = name.lowercased()
        return lower == "shell" || lower == "run_command" || lower == "wait_for_job" || lower == "bash"
    }

    var canExpand: Bool {
        if isRunning && isShellLike { return true }
        let summary = summaryText
        return summary.count > 90 || summary.contains("\n") || !output.isEmpty
    }

    var formattedElapsed: String? {
        guard let elapsed = elapsedSeconds, elapsed >= 0.05 else { return nil }
        return Self.formatDuration(elapsed)
    }

    func liveElapsedText(now: Date = Date()) -> String? {
        if isRunning {
            guard let startedAt else { return nil }
            let elapsed = max(0, now.timeIntervalSince(startedAt))
            guard elapsed >= 0.2 else { return nil }
            return Self.formatDuration(elapsed)
        }
        return formattedElapsed
    }

    static func formatDuration(_ elapsed: Double) -> String {
        if elapsed < 10 { return String(format: "%.1fs", elapsed) }
        if elapsed < 59.5 { return "\(Int(elapsed.rounded()))s" }
        let totalSecs = Int(elapsed.rounded())
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        return "\(mins)m\(secs)s"
    }
}

/// One ordered block inside a turn: assistant markdown or a tool summary.
enum PCodePeekBlock: Identifiable {
    /// A whole assistant message, rendered as one `StructuredText` so selection spans its blocks.
    case markdown(id: Int, text: String)
    case tool(PCodePeekToolCall)
    /// A mid-turn steering message delivered during the turn.
    case steering(id: Int, text: String)

    var id: String {
        switch self {
        case .markdown(let id, _): return "m:\(id)"
        case .tool(let call): return "t:\(call.id)"
        case .steering(let id, _): return "s:\(id)"
        }
    }
}

/// One prompt and its response/tool calls from `transcript.jsonl`.
struct PCodePeekTurn: Identifiable {
    enum Status: String {
        case complete
        case cancelled
        case failed
        case running
    }

    let id: Int
    let prompt: String
    var blocks: [PCodePeekBlock]
    var status: Status
    let side: Bool
    var error: String? = nil
    /// The `/tree` node to fork from to keep this whole turn: its `run_id`, or the last
    /// continuation's. Nil for `/btw` side turns and transcripts without run IDs.
    var turnID: String? = nil
}

/// Lock-free, cached reader for `~/.local/state/pcode/sessions/<id>/transcript.jsonl`.
///
/// Mirrors `sessions.session_turns()` in pcode: pre-filters lines by the 6 turn-level
/// record markers before JSON parsing so streaming deltas are skipped at raw byte speed.
final class PCodeTranscriptLoader {
    static let shared = PCodeTranscriptLoader()

    private struct CacheEntry {
        let mtime: Date
        let size: UInt64
        let turns: [PCodePeekTurn]
    }

    private let lock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private var cacheOrder: [String] = []
    private static let maxCacheEntries = 32

    private static let kindMarkers: [Data] = [
        Data("\"turn_started\"".utf8),
        Data("\"steering\"".utf8),
        Data("\"Message\"".utf8),
        Data("\"ToolSummary\"".utf8),
        Data("\"turn_completed\"".utf8),
        Data("\"turn_cancelled\"".utf8),
        Data("\"turn_failed\"".utf8),
    ]

    private init() {}

    func load(sessionID: String, completion: @escaping (Result<[PCodePeekTurn], Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = self.loadSync(sessionID: sessionID)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private enum LoadError: LocalizedError {
        case invalidSessionID
        case missingTranscript
        case symlinkedSession

        var errorDescription: String? {
            switch self {
            case .invalidSessionID: return "Invalid session ID."
            case .missingTranscript: return "No transcript file found for this session."
            case .symlinkedSession: return "Refusing to read a symlinked session."
            }
        }
    }

    private func loadSync(sessionID: String) -> Result<[PCodePeekTurn], Error> {
        guard PCode.valid(sessionID, length: 1...64) else {
            return .failure(LoadError.invalidSessionID)
        }
        let dir = PCodeSessionInfo.root.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl")

        if isSymlink(dir) || isSymlink(path) {
            return .failure(LoadError.symlinkedSession)
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path.path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return .failure(LoadError.missingTranscript)
        }

        if let cached = cachedTurns(for: sessionID, mtime: mtime, size: size) {
            return .success(cached)
        }

        do {
            let data = try Data(contentsOf: path, options: .mappedIfSafe)
            let turns = Self.parseTranscript(data)
            storeCache(sessionID: sessionID, mtime: mtime, size: size, turns: turns)
            return .success(turns)
        } catch {
            return .failure(error)
        }
    }

    private func isSymlink(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]) else { return false }
        return values.isSymbolicLink == true
    }

    private func cachedTurns(for sessionID: String, mtime: Date, size: UInt64) -> [PCodePeekTurn]? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[sessionID], entry.mtime == mtime, entry.size == size else {
            return nil
        }
        return entry.turns
    }

    private func storeCache(sessionID: String, mtime: Date, size: UInt64, turns: [PCodePeekTurn]) {
        lock.lock()
        defer { lock.unlock() }
        cache[sessionID] = CacheEntry(mtime: mtime, size: size, turns: turns)
        cacheOrder.removeAll { $0 == sessionID }
        cacheOrder.append(sessionID)
        while cacheOrder.count > Self.maxCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    static func parseTranscript(_ data: Data) -> [PCodePeekTurn] {
        var turns: [PCodePeekTurn] = []
        var byRun: [String: Int] = [:]
        var currentIndex: Int?
        var nextBlockID = 0
        let newline = UInt8(ascii: "\n")

        var lineStart = data.startIndex
        let end = data.endIndex

        while lineStart < end {
            let lineEnd = data[lineStart..<end].firstIndex(of: newline) ?? end
            let line = data[lineStart..<lineEnd]
            lineStart = lineEnd < end ? data.index(after: lineEnd) : end

            guard !line.isEmpty else { continue }
            guard kindMarkers.contains(where: { line.range(of: $0) != nil }) else { continue }

            guard let obj = try? JSONSerialization.jsonObject(with: line, options: []),
                  let record = obj as? [String: Any],
                  let kind = record["kind"] as? String
            else { continue }

            let runID = record["run_id"] as? String

            if kind == "turn_started" {
                guard let prompt = record["prompt"] as? String else { continue }
                let isContinuation = (record["continuation"] as? Bool) == true
                let isSide = (record["side"] as? Bool) == true
                let treeID = PCodeJournalBranches.isMainTurnStart(record) && !(runID ?? "").isEmpty
                    ? runID : nil

                if isContinuation, let idx = currentIndex,
                   prompt.isEmpty || turns[idx].prompt == prompt {
                    turns[idx].status = .running
                    turns[idx].error = nil
                    if let runID { byRun[runID] = idx }
                    if let treeID { turns[idx].turnID = treeID }
                    continue
                }

                let idx = turns.count
                turns.append(PCodePeekTurn(
                    id: idx,
                    prompt: prompt,
                    blocks: [],
                    status: .running,
                    side: isSide,
                    turnID: isSide ? nil : treeID))
                if let runID { byRun[runID] = idx }
                if !isSide { currentIndex = idx }
                continue
            }

            let targetIndex = (runID.flatMap { byRun[$0] }) ?? currentIndex
            guard let idx = targetIndex else { continue }

            switch kind {
            case "steering":
                if let prompt = record["prompt"] as? String, !prompt.isEmpty {
                    turns[idx].blocks.append(.steering(id: nextBlockID, text: prompt))
                    nextBlockID += 1
                }
            case "Message":
                if let markdown = record["markdown"] as? String, !markdown.isEmpty {
                    turns[idx].blocks.append(.markdown(id: nextBlockID, text: markdown))
                    nextBlockID += 1
                }
            case "ToolSummary":
                let name = (record["name"] as? String) ?? ""
                let detail = (record["detail"] as? String) ?? ""
                let failed = (record["failed"] as? Bool) == true
                let elapsed = record["elapsed_seconds"] as? Double
                let command = (record["command"] as? String) ?? ""
                let call = PCodePeekToolCall(
                    id: nextBlockID,
                    name: name,
                    detail: detail,
                    failed: failed,
                    elapsedSeconds: elapsed,
                    command: command,
                    exitCode: PCodePeekToolCall.exitCode(from: record["exit_code"]))
                turns[idx].blocks.append(.tool(call))
                nextBlockID += 1
            case "turn_completed":
                turns[idx].status = .complete
                turns[idx].error = nil
            case "turn_cancelled":
                turns[idx].status = .cancelled
                turns[idx].error = nil
            case "turn_failed":
                turns[idx].status = .failed
                turns[idx].error = PCodeHostEventDecoder.journalErrorText(
                    from: record["error"] ?? record["side_error"])
            default:
                break
            }
        }

        return turns
    }
}

/// Captures the visual handoff when a peeked session is clicked/opened into the active scrollback.
struct PCodePeekPromotion: Equatable {
    let token: UUID
    let paneID: UUID?
    let sessionID: String?
    let wasLiveCard: Bool
    let wasTerminalPane: Bool

    func matches(pane: PCodeSessionPane) -> Bool {
        if let paneID, paneID == pane.id { return true }
        if let sessionID, !sessionID.isEmpty, pane.sessionID == sessionID { return true }
        return false
    }
}

/// Manages hover and menu-triggered Peek state for `PCodeWorkspaceView`. Resting the
/// pointer on a sidebar row opens Peek; holding `⌥` skips most of the wait.
final class PCodePeekController: ObservableObject {
    enum LoadState {
        case idle
        case loading
        case loaded([PCodePeekTurn])
        case failed(String)
    }

    enum DismissStyle {
        case fadeOut
        case expandIntoActive
    }

    @Published private(set) var target: PCodePeekTarget?
    @Published private(set) var state: LoadState = .idle
    @Published private(set) var pinned: Bool = false
    @Published private(set) var lastDismissStyle: DismissStyle = .fadeOut
    @Published var isReplaying: Bool = false
    @Published var replaySpeed: Double = 1.0

    /// Called whenever `target` changes so the workspace can wake/occlude a live-peeked pane.
    var onTargetChange: (() -> Void)?
    /// Called after Peek dismisses (or mounts a live pane) so keyboard focus stays on the selected session.
    var onRestoreFocus: (() -> Void)?
    /// The workspace window, used to scope local event monitors away from sheets and other windows.
    var windowProvider: (() -> NSWindow?)?
    /// False while something else owns the pointer (a context menu is tracking), so a hover
    /// dwell does not open Peek behind it.
    var canOpenOnHover: (() -> Bool)?

    private var hoveredRow: PCodePeekTarget?
    private var hoveringOverlay = false
    private var optionPressed = false
    private var openWork: DispatchWorkItem?
    /// The row `openWork` will open, so leaving another row does not cancel it.
    private var pendingOpenRow: PCodePeekTarget?
    private var closeWork: DispatchWorkItem?
    private var flagsMonitor: Any?
    private var keyMonitor: Any?
    private var loadToken = UUID()

    /// Plain hover waits long enough that sweeping across the sidebar to click a row
    /// does not flash Peek open.
    private static let hoverDwellDelay: TimeInterval = 0.45
    private static let hoverOpenDelay: TimeInterval = 0.14
    private static let hoverCloseGrace: TimeInterval = 0.22

    var isShowing: Bool { target != nil }

    func startMonitoring() {
        stopMonitoring()
        optionPressed = Self.isOptionOnly(NSEvent.modifierFlags)
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            if let window = self.windowProvider?() {
                guard window.isKeyWindow, window.attachedSheet == nil,
                      event.window == nil || event.window === window
                else { return event }
            }
            self.handleFlagsChanged(event.modifierFlags)
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.target != nil else { return event }
            if let window = self.windowProvider?() {
                guard event.window === window, window.attachedSheet == nil else { return event }
            }
            // Escape dismisses Peek without reaching the underlying terminal (ignoring Caps Lock).
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && mods.isEmpty {
                self.dismiss()
                return nil
            }
            return event
        }
    }

    func stopMonitoring() {
        openWork?.cancel()
        openWork = nil
        closeWork?.cancel()
        closeWork = nil
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    deinit { stopMonitoring() }

    private static func isOptionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.option, .command, .control, .shift]
        return flags.intersection(relevant) == .option
    }

    private func handleFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        let nowOption = Self.isOptionOnly(flags)
        guard nowOption != optionPressed else { return }
        optionPressed = nowOption
        // Pressing ⌥ over a row hurries a pending dwell; releasing it leaves Peek alone.
        if nowOption, let hoveredRow, target != hoveredRow {
            scheduleOpen(for: hoveredRow, delay: target == nil ? Self.hoverOpenDelay : 0)
        }
    }

    func rowHoverChanged(_ rowTarget: PCodePeekTarget, hovering: Bool) {
        if hovering {
            hoveredRow = rowTarget
            closeWork?.cancel()
            closeWork = nil
            optionPressed = Self.isOptionOnly(NSEvent.modifierFlags)

            if target != nil && !pinned {
                // Already peeking in hover mode: switch immediately as pointer scans rows.
                openWork?.cancel()
                openWork = nil
                if target != rowTarget { show(rowTarget, pinned: false) }
            } else if !pinned || optionPressed {
                // A pinned (menu-opened) Peek stays put unless ⌥ asks for another.
                scheduleOpen(for: rowTarget, delay: optionPressed ? Self.hoverOpenDelay : Self.hoverDwellDelay)
            }
        } else {
            if hoveredRow == rowTarget { hoveredRow = nil }
            if pendingOpenRow == rowTarget {
                openWork?.cancel()
                openWork = nil
                pendingOpenRow = nil
            }
            if target != nil && !pinned && !hoveringOverlay {
                scheduleClose()
            }
        }
    }

    func overlayHoverChanged(_ hovering: Bool) {
        hoveringOverlay = hovering
        if hovering {
            closeWork?.cancel()
            closeWork = nil
        } else if !pinned && hoveredRow == nil {
            scheduleClose()
        }
    }

    func peekFromMenu(_ menuTarget: PCodePeekTarget) {
        openWork?.cancel()
        openWork = nil
        closeWork?.cancel()
        closeWork = nil
        show(menuTarget, pinned: true)
    }

    /// Promote the active Peek into the main detail scrollback if `target` matches
    /// the session being selected/opened; otherwise performs a normal quiet dismiss.
    func promoteToActive(
        paneID: UUID? = nil,
        sessionID: String? = nil,
        isTerminalPane: Bool = false
    ) -> PCodePeekPromotion? {
        guard let current = target,
              current.matches(paneID: paneID, sessionID: sessionID)
        else {
            dismiss(restoreFocus: false)
            return nil
        }
        let promotion = PCodePeekPromotion(
            token: UUID(),
            paneID: paneID ?? current.paneID,
            sessionID: sessionID ?? current.sessionID,
            wasLiveCard: current.isOpen,
            wasTerminalPane: current.isOpen && isTerminalPane
        )
        openWork?.cancel()
        openWork = nil
        closeWork?.cancel()
        closeWork = nil
        loadToken = UUID()
        lastDismissStyle = .expandIntoActive
        target = nil
        state = .idle
        pinned = false
        isReplaying = false
        hoveredRow = nil
        hoveringOverlay = false
        onTargetChange?()
        return promotion
    }

    func dismiss(restoreFocus: Bool = true) {
        openWork?.cancel()
        openWork = nil
        closeWork?.cancel()
        closeWork = nil
        loadToken = UUID()
        let hadTarget = target != nil
        lastDismissStyle = .fadeOut
        target = nil
        state = .idle
        pinned = false
        isReplaying = false
        hoveredRow = nil
        hoveringOverlay = false
        if hadTarget {
            onTargetChange?()
            if restoreFocus { onRestoreFocus?() }
        }
    }

    func windowDidResignKey() {
        optionPressed = false
        hoveredRow = nil
        openWork?.cancel()
        openWork = nil
        if !pinned {
            dismiss(restoreFocus: false)
        }
    }

    func clearHover(paneID: UUID) {
        if hoveredRow?.paneID == paneID {
            hoveredRow = nil
            openWork?.cancel()
            openWork = nil
        }
        if target?.paneID == paneID {
            dismiss()
        }
    }

    func clearHover(sessionID: String) {
        if hoveredRow?.sessionID == sessionID {
            hoveredRow = nil
            openWork?.cancel()
            openWork = nil
        }
        if target?.sessionID == sessionID {
            dismiss()
        }
    }

    /// Called when a sidebar task row disappears (e.g. list collapsed, scrolled, or moved out of
    /// `pendingTasks`). Leaves pinned peeks and actively hovered cards open; only cancels pending
    /// hover dwell or schedules close if the pointer is no longer on the card.
    func rowHoverEnded(taskID: String, projectPath: String) {
        let targetID = "\(projectPath)::\(taskID)"
        if hoveredRow?.taskTarget?.id == targetID {
            hoveredRow = nil
        }
        if pendingOpenRow?.taskTarget?.id == targetID {
            openWork?.cancel()
            openWork = nil
            pendingOpenRow = nil
        }
        if target?.taskTarget?.id == targetID, !pinned, !hoveringOverlay, hoveredRow == nil {
            scheduleClose()
        }
    }

    func clearHover(taskID: String, projectPath: String) {
        let targetID = "\(projectPath)::\(taskID)"
        if hoveredRow?.taskTarget?.id == targetID {
            hoveredRow = nil
        }
        if pendingOpenRow?.taskTarget?.id == targetID {
            openWork?.cancel()
            openWork = nil
            pendingOpenRow = nil
        }
        if target?.taskTarget?.id == targetID {
            dismiss(restoreFocus: true)
        }
    }

    func clearHoverAndUnpinned() {
        hoveredRow = nil
        openWork?.cancel()
        openWork = nil
        if !pinned {
            dismiss()
        }
    }

    private func scheduleOpen(for rowTarget: PCodePeekTarget, delay: TimeInterval) {
        openWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hoveredRow == rowTarget else { return }
            self.pendingOpenRow = nil
            if let window = self.windowProvider?() {
                guard window.isKeyWindow, window.attachedSheet == nil else { return }
            }
            guard NSEvent.pressedMouseButtons == 0, self.canOpenOnHover?() != false else { return }
            self.show(rowTarget, pinned: false)
        }
        openWork = work
        pendingOpenRow = rowTarget
        if delay <= 0 {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func scheduleClose() {
        closeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pinned, !self.hoveringOverlay, self.hoveredRow == nil else { return }
            self.dismiss()
        }
        closeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverCloseGrace, execute: work)
    }

    private func show(_ newTarget: PCodePeekTarget, pinned: Bool) {
        self.pinned = pinned
        self.lastDismissStyle = .fadeOut
        if target == newTarget {
            if newTarget.isOpen || newTarget.taskTarget != nil { return }
            if case .loaded = state { return }
        }
        target = newTarget
        isReplaying = false
        loadToken = UUID()

        // Open sessions and backlog tasks render directly — no transcript load needed.
        if newTarget.isOpen || newTarget.taskTarget != nil {
            state = .idle
            onTargetChange?()
            if newTarget.isOpen {
                // Keep keyboard focus on the selected session if any subview in the peeked pane grabbed it.
                DispatchQueue.main.async { [weak self] in self?.onRestoreFocus?() }
            }
            return
        }

        guard let sessionID = newTarget.sessionID else {
            state = .failed("No transcript available for this session.")
            onTargetChange?()
            return
        }

        state = .loading
        onTargetChange?()
        let token = loadToken

        PCodeTranscriptLoader.shared.load(sessionID: sessionID) { [weak self] result in
            guard let self, self.loadToken == token else { return }
            switch result {
            case .success(let turns):
                self.state = .loaded(turns)
            case .failure(let error):
                self.state = .failed(error.localizedDescription)
            }
        }
    }
}

/// Transparent overlay that forwards scroll-wheel events to a live-peeked session's
/// transcript scroll view while blocking mouse clicks from stealing focus or sending input.
private struct PCodePeekScrollShield: NSViewRepresentable {
    let pane: PCodeSessionPane

    func makeNSView(context: Context) -> ShieldView {
        let view = ShieldView()
        view.targetSurface = pane.surface
        view.pane = pane
        return view
    }

    func updateNSView(_ nsView: ShieldView, context: Context) {
        nsView.targetSurface = pane.surface
        nsView.pane = pane
    }

    static func dismantleNSView(_ nsView: ShieldView, coordinator: ()) {
        nsView.releaseTranscriptFocus()
    }

    final class ShieldView: NSView {
        weak var targetSurface: Ghostty.SurfaceView?
        /// A native-composer pane has no surface; its transcript is found through the pane.
        weak var pane: PCodeSessionPane?

        override func scrollWheel(with event: NSEvent) {
            if let transcript = peekedTranscript {
                transcript.scrollWheel(with: event)
            } else {
                targetSurface?.scrollWheel(with: event)
            }
        }

        /// The peeked pane's own transcript, the one its view mounted under this
        /// shield; never another pane's, which a search of the view tree could find.
        private var peekedTranscript: PCodeTranscriptScrollView? {
            guard let transcript = targetSurface?.pcodeTranscriptScrollView ?? pane?.transcriptScrollView,
                  transcript.window === window,
                  !transcript.isHiddenOrHasHiddenAncestor else { return nil }
            return transcript
        }

        /// Clicks over the peeked transcript reach it, so its per-turn actions (copy, branch,
        /// fork) work; clicks anywhere else in the pane stop here.
        override func hitTest(_ point: NSPoint) -> NSView? {
            if let transcript = peekedTranscript, let superview {
                let local = transcript.convert(superview.convert(point, to: nil), from: nil)
                if transcript.bounds.contains(local) {
                    holdTranscriptFocus(transcript)
                    return nil
                }
            }
            return super.hitTest(point)
        }

        /// The transcript whose click-to-focus this shield turned off, to turn back on.
        private weak var unfocusedTranscript: PCodeTranscriptScrollView?

        private func holdTranscriptFocus(_ transcript: PCodeTranscriptScrollView) {
            guard unfocusedTranscript !== transcript else { return }
            releaseTranscriptFocus()
            transcript.transcriptDocumentView.focusesOnClick = false
            unfocusedTranscript = transcript
        }

        func releaseTranscriptFocus() {
            unfocusedTranscript?.transcriptDocumentView.focusesOnClick = true
            unfocusedTranscript = nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { releaseTranscriptFocus() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
    }
}

/// Scrollable floating preview of a session, in a card beside the sidebar that is capped
/// at `cardMaxWidth` so the selected session stays visible behind it:
/// - For open (non-selected) sessions: mounts the live pane (does not switch selection or
///   mark unseen responses as read). Its transcript takes clicks so the per-turn actions
///   work; everything else in the pane is shielded. A terminal pane fills the detail area
///   instead, since a smaller card would resize its PTY and reflow the hidden session.
/// - For closed (saved) sessions: renders the saved transcript, with per-turn fork actions.
struct PCodePeekOverlay: View {
    static let cardMaxWidth: CGFloat = 780

    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var peek: PCodePeekController
    @ObservedObject private var typography = PCodeTypography.shared
    @ObservedObject private var transcriptPrefs = PCodeTranscriptPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let resolveLivePane: (UUID) -> PCodeSessionPane?
    /// Fork a saved session into a new one from a turn (turn ID, turn number, prompt excerpt).
    let onForkFromTurn: (PCodePeekTarget, String, Int?, String) -> Void
    let onOpen: (PCodePeekTarget) -> Void

    private var cardBackground: Color {
        let base = NSColor(ghostty.config.backgroundColor)
        let target: NSColor = base.isLightColor ? .white : .white
        let fraction: CGFloat = base.isLightColor ? 0.04 : 0.05
        return Color(nsColor: base.blended(withFraction: fraction, of: target) ?? .windowBackgroundColor)
    }

    private var transcriptColorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    private var transcriptTheme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: NSColor(ghostty.config.backgroundColor),
            foreground: NSColor(ghostty.config.foregroundColor))
    }

    private func showsBackdrop(for target: PCodePeekTarget) -> Bool {
        if target.taskTarget != nil { return true }
        if target.isOpen, let paneID = target.paneID, let livePane = resolveLivePane(paneID) {
            return livePane.surface == nil
        }
        return !target.isOpen
    }

    var body: some View {
        let isOpen = peek.target != nil
        let isExpanding = peek.lastDismissStyle == .expandIntoActive
        // When promoting Peek into the active scrollback, disable the exit animation here so
        // `livePeekView`, `transcriptPeekView`, and the backdrop unmount on frame 0 with zero
        // NSView dual-mount or double scrim; `PCodePeekRevealOverlay` handles the expansion.
        let animation: Animation? = isExpanding
            ? nil
            : PCodeMotion.peek(isOpen: isOpen, reduceMotion: reduceMotion)

        ZStack(alignment: .leading) {
            if let target = peek.target, showsBackdrop(for: target) {
                Color.black.opacity(0.28)
                    .contentShape(Rectangle())
                    .onTapGesture { peek.dismiss() }
                    .transition(.opacity)
            }

            if let target = peek.target {
                if let taskTarget = target.taskTarget {
                    taskPeekView(taskTarget)
                        .transition(PCodeMotion.peekTransition(reduceMotion: reduceMotion))
                } else if target.isOpen, let paneID = target.paneID, let livePane = resolveLivePane(paneID) {
                    // Terminal panes wrap a single `Ghostty.SurfaceView`, so never hold them
                    // mounted during an exit transition where another selection could mount them.
                    livePeekView(target: target, pane: livePane)
                        .transition(
                            livePane.surface != nil
                                ? .asymmetric(
                                    insertion: AnyTransition(PCodeMotion.peekTransition(reduceMotion: reduceMotion)),
                                    removal: .identity
                                )
                                : AnyTransition(PCodeMotion.peekTransition(reduceMotion: reduceMotion))
                        )
                } else if !target.isOpen {
                    transcriptPeekView(target: target)
                        .transition(PCodeMotion.peekTransition(reduceMotion: reduceMotion))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .allowsHitTesting(isOpen)
        .animation(animation, value: isOpen)
    }

    private func taskPeekView(_ taskTarget: PCodeTaskEditTarget) -> some View {
        floatingCard(border: Color.primary.opacity(transcriptColorScheme == .dark ? 0.16 : 0.12)) {
            PCodeTaskPeekCard(
                workspace: workspace,
                projectPath: taskTarget.projectPath,
                taskID: taskTarget.task.id,
                fallbackTask: taskTarget.task,
                onOpenDetail: { startInEditMode in
                    peek.dismiss(restoreFocus: false)
                    let latest = workspace.tasks(for: taskTarget.projectPath)
                        .first(where: { $0.id == taskTarget.task.id }) ?? taskTarget.task
                    workspace.editingTask = PCodeTaskEditTarget(
                        projectPath: taskTarget.projectPath,
                        task: latest,
                        startInEditMode: startInEditMode
                    )
                },
                onDismiss: { restoreFocus in
                    peek.dismiss(restoreFocus: restoreFocus)
                }
            )
            .id(taskTarget.id)
            .environmentObject(ghostty)
        }
        .environment(\.colorScheme, transcriptColorScheme)
    }

    /// Floating card beside the sidebar (backdrop is managed separately so it fades edge-to-edge).
    private func floatingCard<Content: View>(
        border: Color,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: Self.cardMaxWidth, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(border, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.42), radius: 24, y: 10)
            .padding(.leading, 8)
            .padding(.trailing, 16)
            .padding(.vertical, 14)
            .onHover { peek.overlayHoverChanged($0) }
    }

    @ViewBuilder
    private func livePeekView(target: PCodePeekTarget, pane: PCodeSessionPane) -> some View {
        if pane.surface == nil {
            floatingCard(border: Color.accentColor.opacity(0.75)) {
                livePeekCard(target: target, pane: pane)
            }
        } else {
            // A terminal pane fills the detail area, at the size it was presized to.
            livePeekCard(target: target, pane: pane)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.75), lineWidth: 2)
                        .padding(1)
                        .allowsHitTesting(false)
                )
                .onHover { peek.overlayHoverChanged($0) }
        }
    }

    private func livePeekCard(target: PCodePeekTarget, pane: PCodeSessionPane) -> some View {
        ZStack(alignment: .topTrailing) {
            PCodeSessionPaneView(pane: pane, showInspector: false, interactive: false)
                .id(pane.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ghostty.config.backgroundColor)

            // Scroll the live pane and use its transcript's turn actions, without letting
            // clicks elsewhere steal focus or type into it.
            PCodePeekScrollShield(pane: pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Live Peek")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text("·")
                    .foregroundStyle(.secondary)
                Text(target.title)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 260, alignment: .leading)

                Button {
                    onOpen(target)
                } label: {
                    Text("Switch")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    peek.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close Peek (Esc)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .padding(.top, 10)
            .padding(.trailing, 14)
        }
    }

    private func transcriptPeekView(target: PCodePeekTarget) -> some View {
        floatingCard(border: Color.primary.opacity(0.15)) {
            VStack(spacing: 0) {
                header(for: target)
                Divider()
                content(for: target)
                Divider()
                footer
            }
            .background(cardBackground)
            .environment(\.colorScheme, transcriptColorScheme)
        }
    }

    private func header(for target: PCodePeekTarget) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "eye")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(target.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if target.isOpen {
                        Text("Open")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.08))
                            .clipShape(Capsule())
                    }
                }
                HStack(spacing: 8) {
                    Text(PCodeWorkspace.abbreviatePath(target.directory))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let count = resolvedTurnCount(for: target), count > 0 {
                        Text("·")
                        Text(count == 1 ? "1 turn" : "\(count) turns")
                    }
                    if let rel = PCodeWorkspace.relativeTime(target.updatedDate) {
                        Text("·")
                        Text(rel)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                onOpen(target)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: target.isOpen ? "arrow.right.circle" : "arrow.up.right.square")
                        .font(.system(size: 11, weight: .medium))
                    Text(target.isOpen ? "Switch to Session" : "Open Session")
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.18))
                .foregroundStyle(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                peek.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close Peek (Esc)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func resolvedTurnCount(for target: PCodePeekTarget) -> Int? {
        if case .loaded(let turns) = peek.state {
            return turns.count
        }
        return target.turnsHint
    }

    @ViewBuilder
    private func content(for target: PCodePeekTarget) -> some View {
        switch peek.state {
        case .idle, .loading:
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading transcript…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            VStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loaded(let turns) where turns.isEmpty:
            VStack(spacing: 6) {
                Text("No turns recorded yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loaded(let turns):
            PCodeTranscriptRepresentable(
                sessionID: target.sessionID ?? "",
                turns: turns,
                theme: transcriptTheme,
                typography: typography,
                pinToBottom: false,
                replayActive: peek.isReplaying,
                replaySpeed: peek.replaySpeed,
                onReplayFinished: {
                    peek.isReplaying = false
                },
                onForkSessionFromTurn: { turnID, turnNumber, excerpt in
                    onForkFromTurn(target, turnID, turnNumber, excerpt)
                })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var hasLoadedTurns: Bool {
        if case .loaded(let turns) = peek.state, !turns.isEmpty {
            return true
        }
        return false
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("hover sidebar to peek")
                .lineLimit(1)
            Text("scroll to read")
                .lineLimit(1)
            Text("esc close")
                .lineLimit(1)
            Spacer(minLength: 8)
            if hasLoadedTurns {
                HStack(spacing: 4) {
                    Button {
                        peek.isReplaying.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: peek.isReplaying ? "stop.fill" : "play.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text(peek.isReplaying ? "Stop" : "Replay")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(peek.isReplaying ? Color.accentColor : Color.primary.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(peek.isReplaying ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Replay this transcript through the live settle-and-reveal pipeline")

                    Button {
                        peek.replaySpeed = (peek.replaySpeed < 2.0) ? 4.0 : 1.0
                    } label: {
                        Text(peek.replaySpeed < 2.0 ? "1×" : "4×")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary.opacity(0.85))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle replay speed between 1× (regular) and 4×")
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            typographyControls
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var typographyControls: some View {
        HStack(spacing: 8) {
            // Tool grouping toggle: Grouped (default) vs Flat
            Button {
                transcriptPrefs.groupTools.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: transcriptPrefs.groupTools ? "rectangle.stack.fill" : "list.bullet")
                        .font(.system(size: 9.5, weight: .medium))
                    Text(transcriptPrefs.groupTools ? "Grouped" : "Flat")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(transcriptPrefs.groupTools ? Color.accentColor : Color.primary.opacity(0.8))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(transcriptPrefs.groupTools ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(transcriptPrefs.groupTools
                ? "Group consecutive tool calls into a single summary line (click for flat list)"
                : "Show each tool call on its own line (click to group)")

            // Style preset toggle: Sans + Mono vs Mono
            HStack(spacing: 2) {
                ForEach(PCodeTypography.Style.allCases) { option in
                    let selected = typography.style == option
                    Button {
                        typography.style = option
                    } label: {
                        Text(option.label)
                            .font(.caption2.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            // Weight cycle button: Regular -> Medium -> Semibold -> Bold
            Button {
                let all = PCodeTypography.Weight.allCases
                if let idx = all.firstIndex(of: typography.weight) {
                    typography.weight = all[(idx + 1) % all.count]
                }
            } label: {
                Text(typography.weight.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Cycle font weight (Regular / Medium / Semibold / Bold)")

            // Size stepper: - 14pt +
            HStack(spacing: 2) {
                Button {
                    typography.decreaseSize()
                } label: {
                    Text("−")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(typography.size <= PCodeTypography.minSize)

                Text("\(Int(typography.size))pt")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.85))
                    .frame(minWidth: 28)

                Button {
                    typography.increaseSize()
                } label: {
                    Text("+")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(typography.size >= PCodeTypography.maxSize)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            Button {
                PCodeSettingsController.shared.show()
            } label: {
                Image(systemName: "textformat")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 20)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Font Settings (⌘,)")
        }
    }
}
