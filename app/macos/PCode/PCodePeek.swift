import AppKit
import Combine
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
    /// Where session search found its query: what the Peek opens on, not part of which
    /// session it is (`==`).
    var searchMatch: PCodeSearchMatch? = nil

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

    static func task(
        _ task: PCodeTask,
        projectPath: String,
        profileName: ((UUID) -> String?)? = nil
    ) -> PCodePeekTarget {
        let lookup: (UUID) -> String? = profileName ?? { id in
            guard Thread.isMainThread else { return nil }
            return MainActor.assumeIsolated { PCodeProfileStore.shared.profile(id: id)?.name }
        }
        return PCodePeekTarget(
            sessionID: nil,
            title: task.title,
            subtitle: PCodeProjectGroup.displayName(forPath: projectPath, profileName: lookup),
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

/// Outline on the sidebar/board row being peeked, distinct from the selected row's accent fill.
/// The preview itself has no coloured edge: the drawer's sidebar-coloured surface sets it apart,
/// and on the floating card an accent edge made the expand reveal look off.
enum PCodePeekStyle {
    static let outline = Color.accentColor.opacity(0.75)
    static let drawerCornerRadius: CGFloat = 16
}

extension View {
    /// Clip a pane, reaching as far under the sidebar (which draws above it) as the Peek
    /// drawer tucks its edge. A clip that cuts through the drawer's rounded corners makes
    /// SwiftUI mask every layer in it.
    func clippedBesideSidebar(_ beside: Bool = true) -> some View {
        let reach = beside ? PCodePeekStyle.drawerCornerRadius : 0
        return padding(.leading, reach).clipped().padding(.leading, -reach)
    }
}

/// Publishes only `peek.target` changes so sidebar rows can outline the peeked item
/// without invalidating `PCodeWorkspace` or re-rendering on Peek load-state updates.
final class PCodePeekTargetMirror: ObservableObject {
    @Published private(set) var target: PCodePeekTarget?
    private var subscription: AnyCancellable?

    static let inactive = PCodePeekTargetMirror()
    private init() {}

    init(peek: PCodePeekController) {
        self.target = peek.target
        self.subscription = peek.$target
            .removeDuplicates { $0 == $1 && $0?.searchMatch == $1?.searchMatch }
            .dropFirst()
            .sink { [weak self] target in
                self?.target = target
            }
    }

    /// True when Peek is previewing this session's row (never the selected row, which has its own fill).
    func isPeeked(paneID: UUID?, sessionID: String?, selectedPaneID: UUID?) -> Bool {
        if let paneID, paneID == selectedPaneID { return false }
        return target?.matches(paneID: paneID, sessionID: sessionID) == true
    }

    /// True when Peek is previewing this backlog task.
    func isPeeked(taskID: String, projectPath: String) -> Bool {
        guard let taskTarget = target?.taskTarget else { return false }
        return taskTarget.task.id == taskID && taskTarget.projectPath == projectPath
    }
}

/// Inline summary of a sub-agent's nested tool/diff calls, attached during projection so
/// the sub-agent stays a single fixed-height row instead of mounting a separate nested pill.
struct PCodeDelegateNestedSummary: Equatable {
    let totalCount: Int
    let failedCount: Int
    let runningCount: Int
    /// Single-line ticker for the active (or latest) nested tool while the sub-agent runs,
    /// e.g. `"Reading PCodeNarration.swift"` or `"Running pytest"`. Nil once settled.
    let activeTicker: String?

    func withActiveTicker(_ ticker: String?) -> PCodeDelegateNestedSummary {
        PCodeDelegateNestedSummary(
            totalCount: totalCount,
            failedCount: failedCount,
            runningCount: runningCount,
            activeTicker: ticker)
    }
}

/// A delegation's recorded identity. Never infer a historical worker from today's settings.
struct PCodeWorkerIdentity: Equatable, Sendable {
    let model: String
    var lead = ""
    var reason = ""

    var shortName: String { Self.shortName(model) }
    var help: String {
        [model, lead.isEmpty ? "" : "Delegated by \(lead)", reason]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func shortName(_ spec: String) -> String {
        let name = PCodeSessionMetadataDisplay.splitModel(spec).name
        let parts = name.split(separator: "-")
        guard parts.count >= 3 else { return name }
        switch parts[0] {
        case "gemini", "gpt":
            guard parts[1].first?.isNumber == true, parts.count == 3, parts[2].allSatisfy(\.isLetter) else { return name }
            return "\(parts[2].capitalized) \(parts[1])"
        case "claude" where parts[2].first?.isNumber == true:
            return parts[1].capitalized + " " + parts.dropFirst(2).joined(separator: ".")
        default: return name
        }
    }
}

struct PCodeWorkerActivity: Equatable {
    let identity: PCodeWorkerIdentity
    let purpose: String

    static func label(_ workers: [Self], lead: String) -> String {
        guard let first = workers.first else { return "" }
        let source = first.identity.lead.isEmpty ? lead : first.identity.lead
        var names: [String] = []
        for worker in workers where !names.contains(worker.identity.shortName) {
            names.append(worker.identity.shortName)
        }
        let models = names.prefix(2).joined(separator: " + ") + (names.count > 2 ? " + …" : "")
        let leadName = PCodeWorkerIdentity.shortName(source)
        let route = leadName.isEmpty || leadName == models ? models : "\(leadName) → \(models)"
        let detail = workers.count > 1 ? "\(workers.count) workers active" : first.purpose
        return detail.isEmpty ? route : "\(route) · \(detail)"
    }
}

/// Parsed once on receipt, not every time tool groups are reprojected.
struct PCodeWorkerPrompt: Equatable {
    let source: String
    let text: String
    /// Nested questions and delayed reports update a delegate far above the
    /// current reply. Anchor each one where it arrived in the conversation.
    var afterItemID: String?

    private init?(source: String, workerID: String?, body: String?) {
        guard let workerID, !workerID.isEmpty, !workerID.contains(where: \.isWhitespace),
              let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.source = source
        text = workerID + "\n" + body
    }

    static func takesArguments(_ name: String) -> Bool {
        name == "ask_parent" || name == "manage_worker"
    }

    // WorkerStatus.question is transient and echoes ask_parent. Use the same
    // executed tool calls for both the live transcript and journal replay.
    static func started(name: String, arguments: String, parentWorkerID: String?) -> Self? {
        guard takesArguments(name),
              let args = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        else { return nil }
        if name == "ask_parent" {
            return Self(source: "worker_question", workerID: parentWorkerID, body: args["question"] as? String)
        }
        guard let action = args["action"] as? String, action == "answer" || action == "message" else { return nil }
        return Self(source: "worker_message", workerID: args["worker_id"] as? String, body: args["text"] as? String)
    }

    // worker_channel.labelled writes worker_id first, then other metadata,
    // then a blank line before the report. Detach notices have no such header.
    static func report(name: String, result: String) -> Self? {
        let prefix = "---\nworker_id: "
        guard PCodeToolGrouper.isDelegateTool(name), result.hasPrefix(prefix),
              let end = result.range(of: "\n---\n\n"),
              let workerID = result[..<end.lowerBound].dropFirst(prefix.count).split(
                separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first
        else { return nil }
        return Self(source: "worker", workerID: String(workerID), body: String(result[end.upperBound...]))
    }
}

/// One tool call (running or settled) summarized in a session transcript.
struct PCodePeekToolCall: Identifiable, Equatable {
    let id: Int
    let name: String
    let detail: String
    let failed: Bool
    private(set) var elapsedSeconds: Double?
    let command: String
    let output: String
    let isRunning: Bool
    let startedAt: Date?
    let isBackgroundJob: Bool
    /// True for an asynchronous `JobFinished` background-shell completion notice (not a
    /// tool call invoked by the model). Can land after the turn's final answer.
    let isJobFinished: Bool
    /// The command's exit status, when its result reported one (`ToolSummary.exit_code`).
    /// `failed` stays the verdict; older transcripts carry no status (nil).
    let exitCode: Int?
    /// Optional human-readable purpose (`ToolStarted.purpose`, e.g. for `wait_for_job`).
    let purpose: String
    /// Host Activity classification (`"shell"`, `"mcp"`, `"other"`, or `""`).
    let toolKind: String
    /// Projected summary of a sub-agent's nested calls (populated by `PCodeToolGrouper`).
    private(set) var nestedSummary: PCodeDelegateNestedSummary?
    var workerIdentity: PCodeWorkerIdentity?
    var workerID: String?
    var workerPrompt: PCodeWorkerPrompt?
    /// A background job's row whose `output` is a folded-in `wait_for_job`'s live stream
    /// rather than the launch call's own result, so its line count is worth showing.
    private(set) var streamsOutput: Bool
    /// The background job id this row refers to (`"j7"`), parsed once at construction so
    /// layout does not re-run regexes or scan `output`. Nil for non-job calls.
    let jobID: String?
    /// Real line count of a live `CommandOutput` snapshot before `capTailLines` clipped
    /// `output` to the tail window, so the trailing label never stalls at the cap.
    let outputLineCount: Int?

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
        isJobFinished: Bool = false,
        exitCode: Int? = nil,
        purpose: String = "",
        toolKind: String = "",
        nestedSummary: PCodeDelegateNestedSummary? = nil,
        streamsOutput: Bool = false,
        jobID: String? = nil,
        outputLineCount: Int? = nil,
        workerIdentity: PCodeWorkerIdentity? = nil,
        workerID: String? = nil,
        workerPrompt: PCodeWorkerPrompt? = nil
    ) {
        self.workerIdentity = workerIdentity
        self.workerID = workerID
        self.workerPrompt = workerPrompt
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
        self.isJobFinished = isJobFinished
        self.exitCode = exitCode
        self.purpose = purpose
        self.toolKind = toolKind
        self.nestedSummary = nestedSummary
        self.streamsOutput = streamsOutput
        self.jobID = jobID ?? Self.resolveJobID(
            name: name, detail: detail, output: output, isBackgroundJob: isBackgroundJob)
        self.outputLineCount = outputLineCount
    }

    // The `with…` copies change one field of `self` rather than calling `init`: a
    // background call with no job marker has a nil `jobID`, and `init` would rescan its
    // whole `output` for one on every copy. Projection copies every delegate row on
    // every re-projection, and that rescan once held the main thread for seconds.
    func withNestedSummary(_ summary: PCodeDelegateNestedSummary?) -> PCodePeekToolCall {
        var copy = self
        copy.nestedSummary = summary
        return copy
    }

    func withStreamsOutput(_ streams: Bool) -> PCodePeekToolCall {
        var copy = self
        copy.streamsOutput = streams
        return copy
    }

    /// The same running call with its clock stopped at `elapsedSeconds`: how a call that has
    /// already settled is drawn while its running look is held (`isClockFrozen`).
    func withFrozenClock(elapsedSeconds: Double) -> PCodePeekToolCall {
        var copy = self
        copy.elapsedSeconds = elapsedSeconds
        return copy
    }

    /// A running call that already has its final duration: it finished, and is only still
    /// drawn as running so its running look lasts long enough to register
    /// (`PCodeCardHolds.minimumRunningLookSeconds`). Its clock shows that
    /// duration rather than counting on past it.
    var isClockFrozen: Bool { isRunning && elapsedSeconds != nil }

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

        let edges = edgeNonEmptyLines(of: output, count: 6)
        let candidates = edges.head + edges.tail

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

    /// The first and last `count` non-empty lines of `text`, each trimmed of `.whitespaces`:
    /// the same as `prefix(count)` / `suffix(count)` of
    /// `text.split(whereSeparator: \.isNewline).map { trim }.filter { !$0.isEmpty }`, but walking
    /// in from each end so a multi-MB tool output costs only its edge lines. The two windows
    /// overlap when `text` has fewer than `2 * count` such lines, exactly as prefix/suffix do.
    static func edgeNonEmptyLines(of text: String, count: Int) -> (head: [String], tail: [String]) {
        guard count > 0, !text.isEmpty else { return ([], []) }

        var head: [String] = []
        var lineStart = text.startIndex
        var index = text.startIndex
        while index < text.endIndex && head.count < count {
            let next = text.index(after: index)
            if text[index].isNewline {
                appendTrimmedIfNonEmpty(text[lineStart..<index], to: &head)
                lineStart = next
            }
            index = next
        }
        if head.count < count && lineStart < text.endIndex {
            appendTrimmedIfNonEmpty(text[lineStart..<text.endIndex], to: &head)
        }

        var tail: [String] = []
        var lineEnd = text.endIndex
        index = text.endIndex
        while index > text.startIndex && tail.count < count {
            let previous = text.index(before: index)
            if text[previous].isNewline {
                appendTrimmedIfNonEmpty(text[index..<lineEnd], to: &tail)
                lineEnd = previous
            }
            index = previous
        }
        if tail.count < count && text.startIndex < lineEnd {
            appendTrimmedIfNonEmpty(text[text.startIndex..<lineEnd], to: &tail)
        }
        tail.reverse()
        return (head, tail)
    }

    private static func appendTrimmedIfNonEmpty(_ line: Substring, to lines: inout [String]) {
        guard !line.isEmpty else { return }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { lines.append(trimmed) }
    }

    /// Purpose and command for a job wait, mirroring foreground `shell` rows (`"<purpose> · <command>"`).
    var jobSubjectText: String {
        if !purpose.isEmpty && !command.isEmpty {
            return "\(purpose) · \(command)"
        }
        return !purpose.isEmpty ? purpose : command
    }

    private static let detailJobIDRegex = try? NSRegularExpression(pattern: #"→\s*(j\d+)\b"#)
    private static let bareJobIDRegex = try? NSRegularExpression(pattern: #"^(j\d+)\b"#)
    private static let jobEnvelopeMarkerRegex = try? NSRegularExpression(
        pattern: #"(?m)^\[j\d+ · (?:running|stopped|exit -?\d+) · [^\]]*\]"#
    )

    private static func firstCapture(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex, !text.isEmpty else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1
        else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    /// Extracts a job id (`"j7"`) from a tool detail containing `"→ j7"`.
    static func extractDetailJobID(_ detail: String) -> String? {
        firstCapture(detailJobIDRegex, in: detail)
    }

    /// Strips the trailing `[jN · outcome · elapsed]` control envelope (and any guidance or
    /// truncation footer lines below it) from a job tool's output so line counts reflect only
    /// what the command printed.
    static func stripJobEnvelope(_ output: String) -> String {
        guard let regex = jobEnvelopeMarkerRegex, !output.isEmpty else { return output }
        let ns = output as NSString
        guard let last = regex.matches(in: output, range: NSRange(location: 0, length: ns.length)).last
        else { return output }
        var prefix = ns.substring(to: last.range.location)
        while prefix.last?.isNewline == true {
            prefix.removeLast()
        }
        return prefix
    }

    private static func resolveJobID(
        name: String,
        detail: String,
        output: String,
        isBackgroundJob: Bool
    ) -> String? {
        if name.lowercased() == "wait_for_job" {
            return firstCapture(bareJobIDRegex, in: detail.trimmingCharacters(in: .whitespaces))
        }
        guard isBackgroundJob else { return nil }
        return extractDetailJobID(detail)
            ?? PCodeInspectorCommandsStore.lastJobMarker(in: output)?.id
    }

    /// Range of the `" → "` that introduces a shell detail's outcome suffix, ignoring any
    /// `" → "` inside `command` itself.
    private func outcomeArrowRange(in detail: String) -> Range<String.Index>? {
        let arrow = " → "
        // A running foreground shell's detail is just its subject/command, never an outcome.
        if isRunning && !isBackgroundJob && !isJobWait {
            return nil
        }
        if !command.isEmpty, let cmdRange = detail.range(of: command) {
            return detail.range(of: arrow, range: cmdRange.upperBound..<detail.endIndex)
        }
        return detail.range(of: arrow, options: .backwards)
    }

    /// A collapsed shell row's text: what it is doing (the stated purpose, else the
    /// command), then its outcome. The job id moves to the trailing column and a
    /// "still running" outcome is the spinner's to tell, so neither repeats here.
    /// The command itself shows once the row is expanded.
    var collapsedShellSubject: String {
        let arrow = " → "
        let head: String
        var outcome: String
        if isJobWait {
            head = purpose.isEmpty ? command : purpose
            outcome = detail.trimmingCharacters(in: .whitespaces)
        } else if let split = outcomeArrowRange(in: detail) {
            head = purpose.isEmpty ? String(detail[..<split.lowerBound]) : purpose
            outcome = String(detail[split.upperBound...])
        } else if failed && !purpose.isEmpty && !detail.isEmpty
            && detail != purpose
            && detail != command
            && !detail.hasPrefix(purpose + " · ")
        {
            // A failed call whose detail was replaced with its bare error (`mergedDetail = error`):
            // keep both the purpose and the reason visible when collapsed.
            head = purpose
            outcome = detail
        } else {
            head = purpose.isEmpty ? (detail.isEmpty ? command : detail) : purpose
            outcome = ""
        }
        // Keep outcome to a single bounded line so multi-line errors cannot break collapsed rows.
        if outcome.contains("\n") || outcome.contains("\r") {
            outcome = outcome
                .components(separatedBy: .newlines)
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
                .trimmingCharacters(in: .whitespaces) ?? ""
        }
        if let id = jobID ?? Self.firstCapture(Self.bareJobIDRegex, in: outcome), outcome.hasPrefix(id) {
            outcome = String(outcome.dropFirst(id.count))
            if outcome.hasPrefix(" · ") { outcome = String(outcome.dropFirst(3)) }
        }
        outcome = outcome.trimmingCharacters(in: .whitespaces)
        if outcome.hasPrefix("→") {
            outcome = String(outcome.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        // A clean exit is the absence of a status glyph, and "still running" is the spinner's
        // to tell (with or without a "preview capped" note); only news reads here.
        if outcome == "still running"
            || outcome == "still running · preview capped"
            || outcome == "exit 0"
            || outcome == "exit 0 · preview capped"
        {
            outcome = ""
        }
        if outcome.count > 80 {
            outcome = String(outcome.prefix(80)) + "…"
        }
        if head.isEmpty { return outcome }
        return outcome.isEmpty ? head : head + arrow + outcome
    }

    /// Single collapsed-line summary shared by tool cards, plain-text copy, nested tickers,
    /// and group window rows.
    var collapsedSummaryText: String {
        isShellLike && !isDelegate ? collapsedShellSubject : summaryText
    }

    /// Whether `collapsedSummaryText` describes the call in words (a shell command's stated
    /// purpose) rather than quoting its command, path or arguments. Rows set the former in
    /// the prose font and the latter in the code font.
    var collapsedSummaryIsDescription: Bool {
        isShellLike && !isDelegate && !purpose.isEmpty
    }

    var summaryText: String {
        if isJobWait {
            return jobSubjectText.isEmpty ? detail : jobSubjectText
        }
        if !detail.isEmpty { return detail }
        if !command.isEmpty { return command }
        return ""
    }

    /// A `delegate_task` call: its row holds a sub-agent's nested calls and its
    /// output is that sub-agent's Markdown report.
    var isDelegate: Bool { PCodeToolGrouper.isDelegateTool(name) }

    /// A sub-agent's task as its row titles it. The host formats a delegation as
    /// `role · task → outcome`; named roles and nontrivial outcomes stay, including a task
    /// that itself contains an arrow.
    var delegateTitle: String {
        let summary = isJobWait ? jobSubjectText : summaryText
        var title = summary.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        for prefix in ["Sub-agent · ", "worker · "] where title.hasPrefix(prefix) {
            title.removeFirst(prefix.count)
        }
        let completed = " → Completed"
        if title.hasSuffix(completed) { title.removeLast(completed.count) }
        return title.isEmpty || title == "worker" ? "Sub-agent" : title
    }

    /// Human-friendly short label for a tool name (`read_file` -> `"read"`, `edit_file` -> `"edit"`,
    /// shell tools -> `"$"`). Shared by tool cards, diff rows, and nested group windows.
    static func friendlyToolName(for rawName: String, isShellLike: Bool = false) -> String {
        if PCodeToolGrouper.isDelegateTool(rawName) { return "Sub-agent" }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        // One name for plan bookkeeping, whichever agent's tool did it (not a bare "update steps").
        if PCodeToolGrouper.isPlanTool(lower) { return "plan" }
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
        if isDelegate && (nestedSummary?.totalCount ?? 0) > 0 { return true }
        let summary = summaryText
        return summary.count > 90 || summary.contains("\n") || !output.isEmpty
    }

    var formattedElapsed: String? {
        guard let elapsed = elapsedSeconds, elapsed >= 0.05 else { return nil }
        return Self.formatDuration(elapsed)
    }

    func liveElapsedText(now: Date = Date()) -> String? {
        if isRunning {
            if isClockFrozen { return formattedElapsed }
            guard let startedAt else { return nil }
            let elapsed = max(0, now.timeIntervalSince(startedAt))
            guard elapsed >= 0.2 else { return nil }
            return Self.formatDuration(elapsed)
        }
        return formattedElapsed
    }

    /// Seconds are padded past a minute (`5m03s`, as the host's job envelopes print them),
    /// so a column of clocks keeps its digits aligned.
    static func formatDuration(_ elapsed: Double) -> String {
        if elapsed < 10 { return String(format: "%.1fs", elapsed) }
        if elapsed < 59.5 { return "\(Int(elapsed.rounded()))s" }
        let totalSecs = Int(elapsed.rounded())
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        return String(format: "%dm%02ds", mins, secs)
    }
}

/// One ordered block inside a turn: assistant markdown or a tool summary.
enum PCodePeekBlock: Identifiable {
    /// A whole assistant message, rendered as one `StructuredText` so selection spans its blocks.
    case markdown(id: Int, text: String, toUser: Bool = false)
    case tool(PCodePeekToolCall)
    /// A mid-turn steering message delivered during the turn.
    case steering(id: Int, text: String, source: String = "")

    var id: String {
        switch self {
        case .markdown(let id, _, _): return "m:\(id)"
        case .tool(let call): return "t:\(call.id)"
        case .steering(let id, _, _): return "s:\(id)"
        }
    }
}

/// One prompt and its response/tool calls from `transcript.jsonl`.
struct PCodePeekTurn: Identifiable {
    enum Status: String {
        case complete
        case cancelled
        case failed
        case interrupted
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
    /// Origin of this main turn's prompt (`""` for user, `"side"` for `/btw`, `"conductor"` for Conductor).
    var promptSource: String = ""
    /// True when this main turn originated from a side thread (`source == "side"`).
    var fromSide: Bool { promptSource == "side" }
}

/// Parser for `~/.local/state/pcode/sessions/<id>/transcript.jsonl` into Peek turns.
///
/// Mirrors `sessions.session_turns()` in pcode: pre-filters lines by the 6 turn-level
/// record markers before JSON parsing so streaming deltas are skipped at raw byte speed.
enum PCodeTranscriptLoader {
    private static let kindMarkers: [Data] = [
        Data("\"turn_started\"".utf8),
        Data("\"steering\"".utf8),
        Data("\"Message\"".utf8),
        Data("\"ToolSummary\"".utf8),
        Data("\"WorkerStatus\"".utf8),
        Data("\"ask_parent\"".utf8),
        Data("\"manage_worker\"".utf8),
        Data("\"turn_completed\"".utf8),
        Data("\"turn_cancelled\"".utf8),
        Data("\"turn_failed\"".utf8),
    ]

    static func parseTranscript(_ data: Data) -> [PCodePeekTurn] {
        var turns: [PCodePeekTurn] = []
        var byRun: [String: Int] = [:]
        var currentIndex: Int?
        var nextBlockID = 0
        var workerIDs: [String: String] = [:]
        var workerStarts: [String: (turn: Int, block: Int, call: PCodePeekToolCall)] = [:]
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
                let hasContinueKind = !((record["continue_kind"] as? String) ?? "").isEmpty
                let hasRequest = !((record["request"] as? String) ?? "").isEmpty
                let isContinuation = (record["continuation"] as? Bool) == true || hasContinueKind || hasRequest
                let isSide = (record["side"] as? Bool) == true
                let treeID = PCodeJournalBranches.isMainTurnStart(record) && !(runID ?? "").isEmpty
                    ? runID : nil

                if isContinuation, !isSide, let idx = currentIndex,
                   hasContinueKind || hasRequest || prompt.isEmpty || turns[idx].prompt == prompt {
                    turns[idx].status = .running
                    turns[idx].error = nil
                    if let runID { byRun[runID] = idx }
                    if let treeID { turns[idx].turnID = treeID }
                    continue
                }

                let idx = turns.count
                let promptSource = isSide ? "" : ((record["source"] as? String) ?? "")
                turns.append(PCodePeekTurn(
                    id: idx,
                    prompt: prompt,
                    blocks: [],
                    status: .running,
                    side: isSide,
                    turnID: isSide ? nil : treeID,
                    promptSource: promptSource))
                if let runID { byRun[runID] = idx }
                if !isSide { currentIndex = idx }
                continue
            }

            let targetIndex = (runID.flatMap { byRun[$0] }) ?? currentIndex
            guard let idx = targetIndex else { continue }

            switch kind {
            case "steering":
                if let prompt = record["prompt"] as? String, !prompt.isEmpty {
                    let source = (record["source"] as? String) ?? ""
                    turns[idx].blocks.append(.steering(id: nextBlockID, text: prompt, source: source))
                    nextBlockID += 1
                }
            case "Message":
                if let markdown = record["markdown"] as? String, !markdown.isEmpty {
                    turns[idx].blocks.append(.markdown(
                        id: nextBlockID, text: markdown, toUser: PCodeNarration.isToUser(record: record)))
                    nextBlockID += 1
                }
            case "WorkerStatus":
                if let id = record["call_id"] as? String, let workerID = record["worker_id"] as? String {
                    workerIDs[id] = workerID
                }
            case "ToolStarted":
                guard let id = record["call_id"] as? String, let name = record["name"] as? String,
                      let arguments = record["arguments"] as? String else { continue }
                let parentID = record["parent_call_id"] as? String ?? ""
                guard workerStarts[id] == nil, let prompt = PCodeWorkerPrompt.started(
                    name: name, arguments: arguments, parentWorkerID: workerIDs[parentID]) else { continue }
                // ask_parent can finish *after* the answering manage_worker call.
                // Reserve its place now so the exchange reads in arrival order.
                let call = PCodePeekToolCall(
                    id: nextBlockID, name: name, detail: "", failed: false, elapsedSeconds: nil,
                    command: "", isRunning: true, workerPrompt: prompt)
                workerStarts[id] = (idx, turns[idx].blocks.count, call)
                turns[idx].blocks.append(.tool(call))
                nextBlockID += 1
            case "ToolSummary":
                let name = (record["name"] as? String) ?? ""
                let start = workerStarts.removeValue(forKey: record["call_id"] as? String ?? "")
                let workerPrompt = start?.call.workerPrompt
                    ?? PCodeWorkerPrompt.report(name: name, result: record["result"] as? String ?? "")
                let detail = (record["detail"] as? String) ?? ""
                let failed = (record["failed"] as? Bool) == true
                let elapsed = record["elapsed_seconds"] as? Double
                let command = (record["command"] as? String) ?? ""
                let call = PCodePeekToolCall(
                    id: start?.call.id ?? nextBlockID,
                    name: name,
                    detail: detail,
                    failed: failed,
                    elapsedSeconds: elapsed,
                    command: command,
                    exitCode: PCodePeekToolCall.exitCode(from: record["exit_code"]),
                    workerPrompt: workerPrompt)
                if let start {
                    turns[start.turn].blocks[start.block] = .tool(call)
                } else {
                    turns[idx].blocks.append(.tool(call))
                    nextBlockID += 1
                }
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
    /// Preserve the card's position even if the promoted session has a different Inspector.
    var placement = PCodePeekPlacement()

    func matches(pane: PCodeSessionPane) -> Bool {
        if let paneID, paneID == pane.id { return true }
        if let sessionID, !sessionID.isEmpty, pane.sessionID == sessionID { return true }
        return false
    }
}

/// Manages hover and menu-triggered Peek state for `PCodeWorkspaceView`. Resting the
/// pointer on a sidebar row opens Peek; holding `⌥` skips most of the wait.
final class PCodePeekController: ObservableObject {
    /// Last rendered position, for promotion and keyboard routing, never a layout input.
    var placement = PCodePeekPlacement()

    struct ClosedPreview {
        let journal: PCodeSettledJournal
        let seed: PCodeSessionSeed
        var digest: PCodePeekDigest?
    }

    enum LoadState {
        case idle
        case loading(PCodeSessionSeed)
        /// The questions and the final answer are here; the whole transcript is still loading.
        case preview(PCodePeekDigest, PCodeSessionSeed)
        case loaded(ClosedPreview)
        case failed(String, PCodeSessionSeed)
    }

    enum DismissStyle {
        case fadeOut
        case expandIntoActive
    }

    @Published private(set) var target: PCodePeekTarget?
    @Published private(set) var state: LoadState = .idle
    @Published private(set) var pinned: Bool = false
    @Published private(set) var lastDismissStyle: DismissStyle = .fadeOut

    /// Called whenever `target` changes so the workspace can wake/occlude a live-peeked pane.
    var onTargetChange: (() -> Void)?
    /// Called after Peek dismisses (or mounts a live pane on passive hover) so keyboard focus stays on the selected session.
    var onRestoreFocus: (() -> Void)?
    /// The workspace window, used to scope local event monitors away from sheets and other windows.
    var windowProvider: (() -> NSWindow?)?
    /// False while something else owns the pointer (a context menu is tracking), so a hover
    /// dwell does not open Peek behind it.
    var canOpenOnHover: (() -> Bool)?
    /// Outcome of inspecting Escape before Peek dismisses itself.
    enum EscapeAction: Equatable {
        /// Nothing inside Peek needs Escape; dismiss Peek and swallow the key.
        case dismissPeek
        /// Let AppKit / IME / an open popover handle Escape natively.
        case passThrough
        /// An open overlay inside Peek (completion, find bar, /btw drawer) was closed; swallow the key.
        case consumed
    }

    /// Checked on bare Escape while Peek is open so IME composition, popovers, completion menus,
    /// transcript Find, or /btw drawers close first without dead-ending or dismissing Peek.
    var handleEscape: (() -> EscapeAction)?

    private var hoveredRow: PCodePeekTarget?
    private var hoveringOverlay = false
    private var optionPressed = false
    private var openWork: DispatchWorkItem?
    /// The row `openWork` will open, so leaving another row does not cancel it.
    private var pendingOpenRow: PCodePeekTarget?
    private var closeWork: DispatchWorkItem?
    private var flagsMonitor: Any?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var mouseMonitor: Any?
    private var isMonitoring = false
    private var scrollSettleWork: DispatchWorkItem?
    /// True from a scroll's first event until it has been quiet for `scrollSettleDelay`.
    /// Rows sliding under a still pointer then report hovers the user never made, so they
    /// only note the row; Peek waits for a full dwell once scrolling stops.
    private(set) var isScrolling = false
    /// The hover Peek this scroll closed: if the pointer settles back on its row, it reopens
    /// at once, so a tiny accidental nudge doesn't cost a dwell and a reload.
    private var targetClosedByScroll: PCodePeekTarget?
    /// Whether the current trackpad gesture began over the Peek card; its momentum is still
    /// reading the card even after the pointer drifts onto the sidebar.
    private var scrollGestureBeganOnOverlay = false
    private var loadToken = UUID()

    /// Plain hover opens once the pointer comes to rest on a row (`restSamples` still
    /// samples, at least `minOpenDelay` in), so a deliberate stop opens fast while a sweep
    /// across the sidebar opens nothing. `hoverDwellDelay` caps the wait for a pointer that
    /// keeps drifting inside one row.
    static let hoverDwellDelay: TimeInterval = 0.45
    static let minOpenDelay: TimeInterval = 0.12
    static let restSampleInterval: TimeInterval = 0.03
    static let restSamples = 3
    /// Pointer travel per sample (points) that still counts as resting.
    static let restDistance: CGFloat = 3
    /// Pointer travel per sample under which a row's transcript is prefetched.
    static let prefetchDistance: CGFloat = 10
    /// While open, the first `freeSwitches` row changes within `switchWindow` swap at once;
    /// past that the pointer is sweeping, so the next swap waits for it to rest (at most
    /// `sweepSwitchMaxDelay`) instead of flashing every row it crosses.
    static let freeSwitches = 2
    static let switchWindow: TimeInterval = 0.6
    static let sweepSwitchMaxDelay: TimeInterval = 0.3
    /// Aim-corridor protection while moving from the sidebar toward the Peek card on its right.
    /// A rightward trajectory within `atan(1 / aimSlopeRatio)` (~63°) of horizontal holds the
    /// current Peek open across neighboring rows and gaps instead of swapping or closing early.
    static let aimTrailWindow: TimeInterval = 0.16
    static let aimRecentWindow: TimeInterval = 0.06
    static let aimSampleMinInterval: TimeInterval = 0.004
    static let aimMinHorizontalTravel: CGFloat = 4
    static let aimSlopeRatio: CGFloat = 0.5
    static let aimSwitchMaxDelay: TimeInterval = 0.75
    // Allow a steady 500 pt/s glide across a 750 pt gutter on a wide display.
    // Stopping or turning away still closes at the next check after hoverCloseGrace.
    static let aimCloseMaxGrace: TimeInterval = 1.55
    static let aimClosePollInterval: TimeInterval = 0.06
    /// How far the pointer must travel before a card held through a list change follows it again:
    /// more than a nudge while reading, less than a row.
    static let holdReleaseDistance: CGFloat = 16
    /// Travel that still counts as the list moving rather than the pointer. Much tighter than
    /// `restDistance`, so slowly crossing a row edge still switches.
    static let holdStartDistance: CGFloat = 1
    /// How long the pointer must have been still; a trail just reset by a switch proves nothing.
    static let holdMinRest: TimeInterval = 0.06
    static let holdPollInterval: TimeInterval = 0.06
    /// Pointer position in screen points; replaceable for tests.
    var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }
    /// Monotonic time source (seconds); replaceable for deterministic tests.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Scheduler for delayed main-queue work; replaceable for deterministic tests.
    var scheduleAfter: (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private struct PointerSample {
        let point: CGPoint
        let time: TimeInterval
    }
    private var pointerTrail: [PointerSample] = []
    private var recentSwitches: [TimeInterval] = []
    /// Set while the open card is held because the list moved under a resting pointer.
    /// Row hovers then only note the row, until the pointer leaves this point for real.
    private var holdPoint: CGPoint?
    private var holdWork: DispatchWorkItem?
    /// Short-lived cache of `PCodeSessionSeed` warmed off the main thread during hover dwell.
    private var prefetchedSeeds: [String: (seed: PCodeSessionSeed, loadedAt: TimeInterval)] = [:]
    private var inFlightSeedKeys: Set<String> = []
    private static let seedCacheTTL: TimeInterval = 15
    private static let seedCacheLimit = 16
    static let hoverOpenDelay: TimeInterval = 0.05
    static let hoverCloseGrace: TimeInterval = 0.22
    /// Bridge nearby rows and short scrolls without sending the conversation back and forth.
    static let splitCloseGrace: TimeInterval = 0.48
    /// Quiet time after the last scroll event (momentum included) before hovers count again.
    static let scrollSettleDelay: TimeInterval = 0.2

    var isShowing: Bool { target != nil }

    /// A split isn't modal. Pinning doesn't transfer focus, so it must not change
    /// the destination halfway through a sequence of effort adjustments.
    func composerShortcutTarget(activeOwnsFocus: Bool) -> PCodePeekTarget? {
        placement.splitWidth != nil && activeOwnsFocus ? nil : target
    }

    func startMonitoring() {
        stopMonitoring()
        isMonitoring = true
        optionPressed = Self.isOptionOnly(NSEvent.modifierFlags)
        syncMouseMonitor()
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
            // Escape dismisses Peek without reaching the underlying terminal (ignoring Caps Lock),
            // unless IME composition or an open overlay inside Peek handles Escape first.
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && mods.isEmpty {
                switch self.handleEscape?() ?? .dismissPeek {
                case .passThrough:
                    return event
                case .consumed:
                    return nil
                case .dismissPeek:
                    self.dismiss()
                    return nil
                }
            }
            return event
        }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            if let window = self.windowProvider?(), event.window !== window { return event }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                self.scrollGestureBeganOnOverlay = self.hoveringOverlay
            }
            if !event.momentumPhase.isEmpty && self.scrollGestureBeganOnOverlay { return event }
            // A finger resting on the trackpad sends empty events; only movement counts.
            if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
                self.noteScroll()
            }
            return event
        }
    }

    /// Called for each scroll event in the window. Scrolling the sidebar closes a hover Peek
    /// rather than swapping it for every row that passes under the pointer.
    func noteScroll() {
        // Scrolling the Peek card's own transcript is reading it, not leaving it.
        guard !hoveringOverlay else { return }
        if !isScrolling {
            isScrolling = true
            cancelPendingOpen()
            if target != nil, !pinned {
                if placement.splitWidth != nil {
                    // A short scroll can settle on the next row before the split closes.
                    scheduleClose(allowAimExtension: false)
                } else {
                    closeForScroll()
                }
            }
        }
        scrollSettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scrollDidSettle() }
        scrollSettleWork = work
        scheduleAfter(Self.scrollSettleDelay, work)
    }

    private func closeForScroll() {
        let row = hoveredRow
        let open = target
        dismiss(restoreFocus: false)
        hoveredRow = row
        targetClosedByScroll = open
    }

    func scrollDidSettle() {
        scrollSettleWork?.cancel()
        scrollSettleWork = nil
        guard isScrolling else { return }
        isScrolling = false
        let closed = targetClosedByScroll
        targetClosedByScroll = nil
        guard let hoveredRow else { return }
        if hoveredRow == closed, target == nil {
            show(hoveredRow, pinned: false)
            return
        }
        // Whatever row the pointer came to rest on starts an ordinary dwell. The pointer is
        // still, but the user moved the list, so this must not count as a row moving on its own.
        followRowHover(hoveredRow, hovering: true, at: now())
    }

    func stopMonitoring() {
        isMonitoring = false
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        scrollSettleWork?.cancel()
        scrollSettleWork = nil
        isScrolling = false
        targetClosedByScroll = nil
        recentSwitches.removeAll()
        pointerTrail.removeAll()
        syncMouseMonitor()
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    /// Track pointer movement only while an unpinned Peek is open so diagonal moves from the
    /// sidebar to the Peek card have a real trajectory with zero overhead otherwise.
    private func syncMouseMonitor() {
        let shouldMonitor = isMonitoring && target != nil && !pinned
        if shouldMonitor {
            guard mouseMonitor == nil else { return }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                guard let self else { return event }
                if let window = self.windowProvider?(), event.window !== window { return event }
                self.notePointerMoved()
                return event
            }
        } else if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    /// Record a pointer position sample for aim-corridor detection (also callable in tests).
    func notePointerMoved() {
        guard target != nil && !pinned else { return }
        _ = recordPointerSample()
    }

    deinit { stopMonitoring() }

    private static func isOptionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.option, .command, .control, .shift]
        return flags.intersection(relevant) == .option
    }

    func handleFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        let nowOption = Self.isOptionOnly(flags)
        guard nowOption != optionPressed else { return }
        optionPressed = nowOption
        // Pressing ⌥ over a row opens immediately when a dwell or Peek is already underway;
        // releasing it leaves Peek alone.
        if nowOption, !isScrolling, let hoveredRow, target != hoveredRow {
            let alreadyWaiting = pendingOpenRow == hoveredRow
            scheduleOpen(for: hoveredRow, delay: (target != nil || alreadyWaiting) ? 0 : Self.hoverOpenDelay)
        }
    }

    func rowHoverChanged(_ rowTarget: PCodePeekTarget, hovering: Bool) {
        let current = now()
        if target != nil && !pinned {
            _ = recordPointerSample(at: current)
        }
        if holdsForMovedRow(rowTarget, hovering: hovering) {
            if hovering {
                hoveredRow = rowTarget
            } else if hoveredRow == rowTarget {
                hoveredRow = nil
            }
            return
        }
        followRowHover(rowTarget, hovering: hovering, at: current)
    }

    /// True when the row changed under a resting pointer (rows reorder, appear and leave as
    /// sessions change state), so the card being read must stay put.
    private func holdsForMovedRow(_ rowTarget: PCodePeekTarget, hovering: Bool) -> Bool {
        guard let target, !pinned, !isScrolling, !hoveringOverlay else { return false }
        // Back on the peeked session's own row, wherever it moved to: nothing to hold.
        if hovering, target == rowTarget
            || target.matches(paneID: rowTarget.paneID, sessionID: rowTarget.sessionID) { return false }
        if holdPoint != nil { return true }
        // The late exit of a row the pointer already left says nothing about the list.
        guard hovering || hoveredRow == rowTarget else { return false }
        // A close or swap already underway came from the pointer itself.
        guard closeWork == nil, pendingOpenRow == nil,
              let first = pointerTrail.first, let latest = pointerTrail.last,
              latest.time - first.time + 1e-6 >= Self.holdMinRest,
              pointerTrail.allSatisfy({
                  hypot($0.point.x - latest.point.x, $0.point.y - latest.point.y) <= Self.holdStartDistance
              })
        else { return false }
        holdPoint = latest.point
        scheduleHoldCheck()
        return true
    }

    /// Polled because the pointer can leave the list, or the window, without another row event.
    private func scheduleHoldCheck() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, let holdPoint = self.holdPoint else { return }
            let current = self.now()
            let point = self.recordPointerSample(at: current)
            // Moving through a context menu or dragging isn't leaving the card either.
            guard hypot(point.x - holdPoint.x, point.y - holdPoint.y) > Self.holdReleaseDistance,
                  self.canOpenHoverNow(countsAsSwitch: true)
            else {
                self.scheduleHoldCheck()
                return
            }
            self.endHold()
            if let row = self.hoveredRow {
                self.followRowHover(row, hovering: true, at: current)
            } else {
                self.scheduleClose(allowAimExtension: true)
            }
        }
        holdWork = work
        scheduleAfter(Self.holdPollInterval, work)
    }

    private func endHold() {
        holdPoint = nil
        holdWork?.cancel()
        holdWork = nil
    }

    private func followRowHover(_ rowTarget: PCodePeekTarget, hovering: Bool, at current: TimeInterval) {
        if hovering {
            hoveredRow = rowTarget
            // Rows sliding under the pointer must not reset the split's close timer.
            if isScrolling { return }
            closeWork?.cancel()
            closeWork = nil
            optionPressed = Self.isOptionOnly(NSEvent.modifierFlags)

            if target != nil && !pinned {
                // Already peeking in hover mode: moving rightward toward the Peek card holds
                // the open card until the pointer settles on the new row; otherwise the first
                // couple of switches are instant and a longer sweep waits for rest.
                cancelPendingOpen()
                guard target != rowTarget || target?.searchMatch != rowTarget.searchMatch else { return }
                if optionPressed {
                    show(rowTarget, pinned: false)
                } else if isMovingTowardOverlay(at: current) {
                    scheduleOpen(
                        for: rowTarget,
                        minDelay: 0,
                        maxDelay: Self.sweepSwitchMaxDelay,
                        countsAsSwitch: true,
                        aimProtected: true
                    )
                } else if hasFreeSwitch() {
                    recordSwitch()
                    show(rowTarget, pinned: false)
                } else {
                    scheduleOpen(for: rowTarget, minDelay: 0, maxDelay: Self.sweepSwitchMaxDelay, countsAsSwitch: true)
                }
            } else if !pinned || optionPressed {
                // A pinned (menu-opened) Peek stays put unless ⌥ asks for another.
                if optionPressed {
                    scheduleOpen(for: rowTarget, delay: Self.hoverOpenDelay)
                } else {
                    scheduleOpen(for: rowTarget, minDelay: Self.minOpenDelay, maxDelay: Self.hoverDwellDelay)
                }
            }
        } else {
            if hoveredRow == rowTarget { hoveredRow = nil }
            if pendingOpenRow == rowTarget {
                cancelPendingOpen()
            }
            if target != nil && !isScrolling && !pinned && !hoveringOverlay && hoveredRow == nil {
                scheduleClose(allowAimExtension: true)
            }
        }
    }

    func overlayHoverChanged(_ hovering: Bool) {
        if target != nil && !pinned {
            _ = recordPointerSample()
        }
        hoveringOverlay = hovering
        if hovering {
            cancelPendingOpen()
            closeWork?.cancel()
            closeWork = nil
        } else if !pinned && hoveredRow == nil {
            scheduleClose(allowAimExtension: false)
        }
    }

    func peekFromMenu(_ menuTarget: PCodePeekTarget) {
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        show(menuTarget, pinned: true)
    }

    /// The pointer takes over from the keyboard: an unpinned Peek follows the row it rests on.
    /// It may only be crossing the list on its way to the card, so no switch is free yet.
    func releasePin() {
        guard pinned else { return }
        pinned = false
        resetPointerTrail()
        syncMouseMonitor()
        for _ in 0..<Self.freeSwitches { recordSwitch() }
    }

    /// Move a showing Peek to another match in the same session.
    private func showMatch(of newTarget: PCodePeekTarget) {
        if target?.searchMatch != newTarget.searchMatch { target = newTarget }
    }

    /// Pin Peek once the user clicks into its composer, opens a picker/popover, or types,
    /// so moving the pointer off the card never dismisses or swaps away mid-interaction.
    func engage() {
        guard target != nil else { return }
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        if !pinned {
            pinned = true
            pointerTrail.removeAll()
            syncMouseMonitor()
        }
    }

    /// Seamlessly swap a closed/dormant Peek target to a newly woken live pane in place
    /// (without stealing focus back to `selectedPane`).
    func promoteToLive(_ liveTarget: PCodePeekTarget) {
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        loadToken = UUID()
        lastDismissStyle = .fadeOut
        pinned = true
        pointerTrail.removeAll()
        syncMouseMonitor()
        state = .idle
        target = liveTarget
        onTargetChange?()
    }

    /// Promote the active Peek into the main detail scrollback if `target` matches
    /// the session being selected/opened; otherwise performs a normal quiet dismiss.
    func promoteToActive(
        paneID: UUID? = nil,
        sessionID: String? = nil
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
            placement: placement
        )
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        loadToken = UUID()
        lastDismissStyle = .expandIntoActive
        target = nil
        state = .idle
        pinned = false
        hoveredRow = nil
        hoveringOverlay = false
        targetClosedByScroll = nil
        recentSwitches.removeAll()
        pointerTrail.removeAll()
        syncMouseMonitor()
        onTargetChange?()
        return promotion
    }

    func dismiss(restoreFocus: Bool = true) {
        cancelPendingOpen()
        closeWork?.cancel()
        closeWork = nil
        loadToken = UUID()
        let hadTarget = target != nil
        lastDismissStyle = .fadeOut
        target = nil
        state = .idle
        pinned = false
        hoveredRow = nil
        hoveringOverlay = false
        targetClosedByScroll = nil
        recentSwitches.removeAll()
        pointerTrail.removeAll()
        syncMouseMonitor()
        if hadTarget {
            onTargetChange?()
            if restoreFocus { onRestoreFocus?() }
        }
    }

    func windowDidResignKey() {
        optionPressed = false
        hoveredRow = nil
        cancelPendingOpen()
        if !pinned {
            dismiss(restoreFocus: false)
        }
    }

    func clearHover(paneID: UUID) {
        if hoveredRow?.paneID == paneID {
            hoveredRow = nil
        }
        if pendingOpenRow?.paneID == paneID {
            cancelPendingOpen()
        }
        if target?.paneID == paneID {
            dismiss()
        }
    }

    func clearHover(sessionID: String) {
        if hoveredRow?.sessionID == sessionID {
            hoveredRow = nil
        }
        if pendingOpenRow?.sessionID == sessionID {
            cancelPendingOpen()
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
            cancelPendingOpen()
        }
        if target?.taskTarget?.id == targetID, !pinned, !hoveringOverlay, hoveredRow == nil {
            scheduleClose(allowAimExtension: false)
        }
    }

    func clearHover(taskID: String, projectPath: String) {
        let targetID = "\(projectPath)::\(taskID)"
        if hoveredRow?.taskTarget?.id == targetID {
            hoveredRow = nil
        }
        if pendingOpenRow?.taskTarget?.id == targetID {
            cancelPendingOpen()
        }
        if target?.taskTarget?.id == targetID {
            dismiss(restoreFocus: true)
        }
    }

    /// Forget the row under the pointer, and the Peek about to open for it.
    func cancelHoverOpen() {
        hoveredRow = nil
        cancelPendingOpen()
    }

    func clearHoverAndUnpinned() {
        hoveredRow = nil
        cancelPendingOpen()
        if !pinned {
            dismiss()
        }
    }

    /// Every explicit change to Peek starts here, so it also ends a hold.
    private func cancelPendingOpen() {
        endHold()
        openWork?.cancel()
        openWork = nil
        pendingOpenRow = nil
    }

    private struct RestProbe {
        let rowTarget: PCodePeekTarget
        let minDelay: TimeInterval
        let maxDelay: TimeInterval
        let countsAsSwitch: Bool
        let aimProtected: Bool
        let start: TimeInterval
        var lastPoint: CGPoint
        var stillSamples: Int
        var prefetched: Bool
    }

    private func scheduleOpen(for rowTarget: PCodePeekTarget, delay: TimeInterval) {
        cancelPendingOpen()
        let work = DispatchWorkItem { [weak self] in
            self?.openIfStillWanted(rowTarget, countsAsSwitch: false)
        }
        openWork = work
        pendingOpenRow = rowTarget
        if delay <= 0 {
            work.perform()
        } else {
            if canOpenHoverNow(countsAsSwitch: false) {
                prefetch(rowTarget)
            }
            scheduleAfter(delay, work)
        }
    }

    /// Open (or switch to) `rowTarget` once the pointer rests on it: `restSamples` samples in
    /// a row moving under `restDistance`, no sooner than `minDelay`, and no later than
    /// `maxDelay` however it moves (or `aimSwitchMaxDelay` while `aimProtected` and still
    /// moving rightward toward the Peek card). Each tick replaces `openWork`, so
    /// `cancelPendingOpen()` stops the chain without retaining `self`.
    private func scheduleOpen(
        for rowTarget: PCodePeekTarget,
        minDelay: TimeInterval,
        maxDelay: TimeInterval,
        countsAsSwitch: Bool = false,
        aimProtected: Bool = false
    ) {
        cancelPendingOpen()
        pendingOpenRow = rowTarget
        let probe = RestProbe(
            rowTarget: rowTarget,
            minDelay: minDelay,
            maxDelay: maxDelay,
            countsAsSwitch: countsAsSwitch,
            aimProtected: aimProtected,
            start: now(),
            lastPoint: pointerLocation(),
            stillSamples: 0,
            prefetched: false
        )
        scheduleRestTick(probe)
    }

    private func scheduleRestTick(_ probe: RestProbe) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.hoveredRow == probe.rowTarget else {
                if self.pendingOpenRow == probe.rowTarget {
                    self.cancelPendingOpen()
                }
                return
            }
            var next = probe
            let current = self.now()
            let pos = (self.target != nil && !self.pinned)
                ? self.recordPointerSample(at: current)
                : self.pointerLocation()
            let moved = hypot(pos.x - next.lastPoint.x, pos.y - next.lastPoint.y)
            next.lastPoint = pos
            let stillAiming = next.aimProtected && self.isMovingTowardOverlay(at: current)
            if stillAiming && moved > 0.5 {
                next.stillSamples = 0
            } else {
                next.stillSamples = moved <= Self.restDistance ? next.stillSamples + 1 : 0
            }
            // Slowing down over a closed session: start reading its transcript now, so
            // the card usually opens with no loading frame. Skip while still crossing toward
            // an open Peek card so diagonal crossings don't warm unrelated transcripts.
            if !next.prefetched, !stillAiming, moved <= Self.prefetchDistance,
               self.canOpenHoverNow(countsAsSwitch: next.countsAsSwitch) {
                next.prefetched = true
                self.prefetch(next.rowTarget)
            }
            let elapsed = current - next.start
            let rested = !stillAiming && elapsed + 1e-6 >= next.minDelay && next.stillSamples >= Self.restSamples
            let cap = stillAiming ? Self.aimSwitchMaxDelay : next.maxDelay
            if rested || elapsed + 1e-6 >= cap {
                self.openIfStillWanted(next.rowTarget, countsAsSwitch: next.countsAsSwitch)
            } else {
                self.scheduleRestTick(next)
            }
        }
        openWork = work
        scheduleAfter(Self.restSampleInterval, work)
    }

    private func canOpenHoverNow(countsAsSwitch: Bool) -> Bool {
        if let window = windowProvider?() {
            guard window.isKeyWindow, window.attachedSheet == nil else { return false }
        }
        guard NSEvent.pressedMouseButtons == 0, canOpenOnHover?() != false else { return false }
        if countsAsSwitch {
            // The open card may have been pinned, closed, or entered while we waited.
            guard target != nil, !pinned, !hoveringOverlay else { return false }
        }
        return true
    }

    @discardableResult
    private func recordPointerSample(at time: TimeInterval? = nil) -> CGPoint {
        let current = time ?? now()
        let pos = pointerLocation()
        if let last = pointerTrail.last, last.time == current, last.point == pos {
            return pos
        }
        let sample = PointerSample(point: pos, time: current)
        // Coalesce high-polling-rate bursts (< 4 ms) without overwriting the resting anchor,
        // so the capped trail always spans at least `aimTrailWindow`.
        if pointerTrail.count >= 2,
           current - pointerTrail[pointerTrail.count - 2].time < Self.aimSampleMinInterval {
            pointerTrail[pointerTrail.count - 1] = sample
        } else {
            pointerTrail.append(sample)
        }
        let cutoff = current - Self.aimTrailWindow
        // Keep the latest sample at or before `cutoff` as the pre-motion resting origin,
        // plus every sample inside the active window.
        if let lastBeforeCutoff = pointerTrail.lastIndex(where: { $0.time <= cutoff }), lastBeforeCutoff > 0 {
            pointerTrail.removeFirst(lastBeforeCutoff)
        }
        if pointerTrail.count > 64 {
            pointerTrail.removeFirst(pointerTrail.count - 64)
        }
        return pos
    }

    private func resetPointerTrail(at time: TimeInterval? = nil) {
        let current = time ?? now()
        pointerTrail = [PointerSample(point: pointerLocation(), time: current)]
    }

    private func sampleAtOrBefore(_ targetTime: TimeInterval) -> PointerSample? {
        guard let idx = pointerTrail.lastIndex(where: { $0.time <= targetTime + 1e-6 }) else { return nil }
        return pointerTrail[idx]
    }

    /// True when recent pointer motion is heading rightward toward Peek within the aim cone.
    private func isMovingTowardOverlay(at current: TimeInterval) -> Bool {
        guard let first = pointerTrail.first, let latest = pointerTrail.last, pointerTrail.count >= 2 else {
            return false
        }
        if let recentAnchor = sampleAtOrBefore(current - Self.aimRecentWindow) {
            let spanIsRecent = current - recentAnchor.time <= Self.aimTrailWindow + 1e-6
            if spanIsRecent {
                let recentDx = latest.point.x - recentAnchor.point.x
                let recentDy = latest.point.y - recentAnchor.point.y
                let recentDist = hypot(recentDx, recentDy)
                if recentDist < Self.aimMinHorizontalTravel {
                    // Distinguish a slow steady rightward glide from coming to rest.
                    if recentDx >= 1.5,
                       recentDx >= abs(recentDy) * Self.aimSlopeRatio,
                       Self.isRightwardVector(from: first.point, to: latest.point) {
                        return true
                    }
                    return false
                }
                return Self.isRightwardVector(dx: recentDx, dy: recentDy)
            }
        }
        return Self.isRightwardVector(from: first.point, to: latest.point)
    }

    private static func isRightwardVector(from start: CGPoint, to end: CGPoint) -> Bool {
        isRightwardVector(dx: end.x - start.x, dy: end.y - start.y)
    }

    private static func isRightwardVector(dx: CGFloat, dy: CGFloat) -> Bool {
        dx >= aimMinHorizontalTravel && dx >= abs(dy) * aimSlopeRatio
    }

    private func openIfStillWanted(_ rowTarget: PCodePeekTarget, countsAsSwitch: Bool) {
        guard hoveredRow == rowTarget else {
            if pendingOpenRow == rowTarget { cancelPendingOpen() }
            return
        }
        openWork = nil
        pendingOpenRow = nil
        guard canOpenHoverNow(countsAsSwitch: countsAsSwitch) else { return }
        if countsAsSwitch {
            recordSwitch()
        }
        show(rowTarget, pinned: false)
    }

    private func pruneSwitches(_ current: TimeInterval) {
        recentSwitches.removeAll { current - $0 > Self.switchWindow }
    }

    private func hasFreeSwitch() -> Bool {
        pruneSwitches(now())
        return recentSwitches.count < Self.freeSwitches
    }

    private func recordSwitch() {
        let current = now()
        pruneSwitches(current)
        recentSwitches.append(current)
    }

    private static func seedCacheKey(for rowTarget: PCodePeekTarget) -> String {
        let sid = rowTarget.sessionID ?? ""
        let model = rowTarget.info?.model ?? ""
        let context = rowTarget.info?.context ?? ""
        let team = rowTarget.info?.team?.spec ?? ""
        let fallback = rowTarget.info?.rateLimitFallbackFrom ?? ""
        let served = rowTarget.info?.servedModel ?? ""
        return "\(sid)|\(rowTarget.directory)|\(rowTarget.info?.projectPath ?? "")|\(model)|\(context)|\(team)|\(fallback)|\(served)"
    }

    /// The seed last read for this row, however old: `refreshSeed` brings it up to date behind
    /// the card, so going back to a session never waits on the disk.
    private func cachedSeed(for rowTarget: PCodePeekTarget) -> PCodeSessionSeed? {
        prefetchedSeeds[Self.seedCacheKey(for: rowTarget)]?.seed
    }

    private func storeSeed(_ seed: PCodeSessionSeed, key: String) {
        if prefetchedSeeds[key] == nil, prefetchedSeeds.count >= Self.seedCacheLimit,
           let oldest = prefetchedSeeds.min(by: { $0.value.loadedAt < $1.value.loadedAt })?.key {
            prefetchedSeeds.removeValue(forKey: oldest)
        }
        prefetchedSeeds[key] = (seed, now())
    }

    /// Read the row's seed off the main thread unless a recent one is held, and hand it to the
    /// card if that row is still the one showing.
    private func refreshSeed(for rowTarget: PCodePeekTarget) {
        let key = Self.seedCacheKey(for: rowTarget)
        if let entry = prefetchedSeeds[key], now() - entry.loadedAt <= Self.seedCacheTTL { return }
        guard inFlightSeedKeys.insert(key).inserted else { return }
        let directory = rowTarget.directory
        let projectPath = rowTarget.info?.projectPath
        let info = rowTarget.info
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let seed = PCodeSessionSeed.load(
                directory: directory,
                projectPath: projectPath,
                info: info
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.inFlightSeedKeys.remove(key)
                self.storeSeed(seed, key: key)
                if let target = self.target, !target.isOpen, Self.seedCacheKey(for: target) == key {
                    self.updateShownSeed(seed)
                }
            }
        }
    }

    private func updateShownSeed(_ seed: PCodeSessionSeed) {
        switch state {
        case .loading(let old) where old != seed: state = .loading(seed)
        case .preview(let digest, let old) where old != seed: state = .preview(digest, seed)
        case .loaded(let shown) where shown.seed != seed:
            state = .loaded(ClosedPreview(journal: shown.journal, seed: seed, digest: shown.digest))
        case .failed(let message, let old) where old != seed: state = .failed(message, seed)
        default: break
        }
    }

    /// Warm `PCodeJournalCache` (and the digest and seed of closed sessions) off the main thread.
    private func prefetch(_ rowTarget: PCodePeekTarget) {
        guard rowTarget.taskTarget == nil, let sessionID = rowTarget.sessionID, !sessionID.isEmpty else { return }
        if rowTarget.isOpen {
            // An open native pane whose transcript isn't parked will preload its journal on Peek open;
            // warming `PCodeJournalCache` during dwell builds its `PCodePreparedHistory` off-thread.
            if let paneID = rowTarget.paneID, PCodeParkedTranscripts.shared.contains(paneID: paneID) {
                return
            }
            PCodeJournalCache.shared.load(sessionID: sessionID) { _ in }
            return
        }
        // The digest alone fills the card. The whole journal waits until the card is showing,
        // so rows merely crossed don't compete with it.
        Task { @MainActor in _ = await PCodePeekDigestCache.shared.load(sessionID) }
        refreshSeed(for: rowTarget)
    }

    private func scheduleClose(allowAimExtension: Bool) {
        closeWork?.cancel()
        let startedAt = now()
        scheduleCloseCheck(
            startedAt: startedAt,
            delay: placement.splitWidth == nil ? Self.hoverCloseGrace : Self.splitCloseGrace,
            allowAimExtension: allowAimExtension
        )
    }

    private func scheduleCloseCheck(startedAt: TimeInterval, delay: TimeInterval, allowAimExtension: Bool) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pinned, !self.hoveringOverlay else { return }
            if self.isScrolling {
                self.closeForScroll()
                return
            }
            guard self.hoveredRow == nil else { return }
            if allowAimExtension {
                let current = self.now()
                _ = self.recordPointerSample(at: current)
                let remaining = Self.aimCloseMaxGrace - (current - startedAt)
                if remaining > 1e-6,
                   self.isMovingTowardOverlay(at: current) {
                    self.scheduleCloseCheck(
                        startedAt: startedAt,
                        delay: min(Self.aimClosePollInterval, remaining),
                        allowAimExtension: true
                    )
                    return
                }
            }
            self.dismiss(restoreFocus: self.placement.splitWidth == nil)
        }
        closeWork = work
        scheduleAfter(delay, work)
    }

    private func show(_ newTarget: PCodePeekTarget, pinned: Bool) {
        self.pinned = pinned
        self.lastDismissStyle = .fadeOut
        if target == newTarget {
            if pinned {
                pointerTrail.removeAll()
            } else if pointerTrail.isEmpty {
                resetPointerTrail()
            }
            syncMouseMonitor()
            showMatch(of: newTarget)
            if newTarget.isOpen || newTarget.taskTarget != nil { return }
            if case .loaded = state { return }
        }
        target = newTarget
        if pinned {
            pointerTrail.removeAll()
        } else {
            resetPointerTrail()
        }
        syncMouseMonitor()
        loadToken = UUID()

        // Open sessions and backlog tasks render directly — no transcript load needed.
        if newTarget.isOpen || newTarget.taskTarget != nil {
            state = .idle
            onTargetChange?()
            if newTarget.isOpen && !pinned {
                // Passive hover keeps keyboard focus on the selected session.
                DispatchQueue.main.async { [weak self] in self?.onRestoreFocus?() }
            }
            return
        }

        let seed: PCodeSessionSeed
        if let cached = cachedSeed(for: newTarget) {
            seed = cached
            refreshSeed(for: newTarget)
        } else {
            seed = PCodeSessionSeed.load(
                directory: newTarget.directory,
                projectPath: newTarget.info?.projectPath,
                info: newTarget.info
            )
            storeSeed(seed, key: Self.seedCacheKey(for: newTarget))
        }

        guard let sessionID = newTarget.sessionID else {
            state = .failed("No transcript available for this session.", seed)
            onTargetChange?()
            return
        }

        let path = PCodeSessionInfo.root
            .appendingPathComponent(sessionID)
            .appendingPathComponent("transcript.jsonl").path
        let digest = MainActor.assumeIsolated { PCodePeekDigestCache.shared.cached(sessionID) }
        if let digest,
           let cached = PCodeJournalCache.shared.cachedIfFresh(sessionID: sessionID, path: path) {
            state = .loaded(ClosedPreview(journal: cached, seed: seed, digest: digest))
            onTargetChange?()
            return
        }

        state = digest.map { $0.hasAnswer ? .preview($0, seed) : .loading(seed) } ?? .loading(seed)
        onTargetChange?()
        let token = loadToken

        // The questions and the final answer first; the whole transcript after them.
        Task { @MainActor [weak self] in
            var digest = digest
            if digest == nil {
                digest = await PCodePeekDigestCache.shared.load(sessionID)
            }
            // Already gone from the card: don't read its whole journal for nobody.
            guard let self, self.loadToken == token else { return }
            if case .loading = self.state, let digest, digest.hasAnswer {
                self.state = .preview(digest, self.shownSeed ?? seed)
            }
            PCodeJournalCache.shared.load(sessionID: sessionID) { [weak self] result in
                guard let self, self.loadToken == token else { return }
                let seed = self.shownSeed ?? seed
                switch result {
                case .success(let journal):
                    self.state = .loaded(ClosedPreview(journal: journal, seed: seed, digest: digest))
                case .failure(let error):
                    self.state = .failed(error.localizedDescription, seed)
                }
            }
        }
    }

    /// The seed the closed card shows now, which `refreshSeed` may have replaced mid-load.
    private var shownSeed: PCodeSessionSeed? {
        switch state {
        case .idle: return nil
        case .loading(let seed), .preview(_, let seed), .failed(_, let seed): return seed
        case .loaded(let shown): return shown.seed
        }
    }
}

/// Compute from the unsplit conversation width, never the resized transcript. Changing
/// Peek targets or pinning the card must not feed a new width back into this decision.
struct PCodePeekPlacement: Equatable {
    var trailingReserve: CGFloat = 0
    var splitWidth: CGFloat?

    /// Peek's share of the room beside other panels: enough for a comfortable column of
    /// text, with the active conversation still plainly the main one.
    static let splitShare: CGFloat = 0.4

    var leadingReserve: CGFloat { splitWidth.map { $0 + PCodeChromeStyle.panelChannelWidth } ?? 0 }

    @MainActor static func sidebar(
        target: PCodePeekTarget?, totalWidth: CGFloat, trailingReserve: CGFloat,
        canSplit: Bool, typography: PCodeTypographySnapshot
    ) -> Self {
        var placement = Self(trailingReserve: trailingReserve)
        guard canSplit, let target, target.taskTarget == nil else { return placement }
        // Protect wide code, tables and diffs as well as prose from rewrapping on hover.
        let activeWidth = max(
            PCodeTranscriptDocumentView.readingMeasures(for: typography).wide
                + 2 * PCodeTranscriptDocumentView.horizontalPadding,
            PCodeNativeSessionPaneContent.cardWidth(for: typography)
                + 2 * PCodeNativeSessionPaneContent.horizontalPadding)
        let free = floor(totalWidth - trailingReserve - activeWidth)
        let channel = PCodeChromeStyle.panelChannelWidth
        guard free >= PCodePeekOverlay.minimumCardWidth + channel else { return placement }
        // The active conversation centers in what is left, which is never narrower than
        // `activeWidth`: its text slides over but keeps its line breaks.
        let share = floor((totalWidth - trailingReserve - channel) * splitShare)
        placement.splitWidth = min(free - channel, PCodePeekOverlay.cardMaxWidth, max(480, share))
        return placement
    }
}

/// A session preview in a drawer beside the active conversation when it fits, otherwise a
/// floating card centered over it, clear of a split Inspector. The drawer comes out of the
/// sidebar, shorter than the conversation and raised over its edge, so it never reads as a
/// second column of the split. A session's card has a
/// header row with its name and the open and close buttons:
/// - For open (non-selected) sessions: mounts the live pane (does not switch selection or
///   mark unseen responses as read). Its transcript takes clicks so the per-turn actions
///   work; everything else in the pane is shielded. A terminal pane fills the detail area
///   instead, since a smaller card would resize its PTY and reflow the hidden session; for
///   the same reason it has no header row, and its name floats centered at the top.
/// - For closed (saved) sessions: renders the saved transcript, with per-turn fork actions.
struct PCodePeekOverlay: View {
    static let cardMaxWidth: CGFloat = 780
    static let minimumCardWidth: CGFloat = 400
    /// Keep a clickable way back to the active pane even when the card fills its available width.
    static let cardSideInset: CGFloat = 56

    /// Keep search results clickable beside a readable card, even over a split workspace.
    /// If both can't fit, center Peek above the results; Escape returns to the list.
    static func searchLayout(totalWidth: CGFloat, panelWidth: CGFloat) -> (leading: CGFloat, sideInset: CGFloat) {
        let available = totalWidth - PCodeChromeStyle.panelOuterInset
        let gutter: CGFloat = 16
        let beside = available - panelWidth
        guard beside >= minimumCardWidth + 2 * gutter else { return (0, gutter) }
        return (panelWidth, min(cardSideInset, (beside - minimumCardWidth) / 2))
    }

    /// Gap above and below the card or drawer. The docked Conductor card shares it so the two
    /// line up when shown side by side.
    static let cardVerticalInset: CGFloat = 14

    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeSurfaceColors) private var windowColors
    let workspace: PCodeWorkspace
    @ObservedObject var peek: PCodePeekController
    @ObservedObject private var typography = PCodeTypography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var sideInset: CGFloat = Self.cardSideInset
    /// The sidebar is right beside this overlay, so the drawer sits flush against it.
    var joinsSidebar = false
    var placement = PCodePeekPlacement()

    func placed(_ placement: PCodePeekPlacement) -> some View {
        var overlay = self
        overlay.placement = placement
        return overlay
            .frame(width: placement.splitWidth)
            .onChange(of: placement, initial: true) { _, next in peek.placement = next }
            .onDisappear { peek.placement = PCodePeekPlacement() }
    }
    let resolveLivePane: (UUID) -> PCodeSessionPane?
    /// Fork a saved session into a new one from a turn (turn ID, turn number, prompt excerpt).
    let onForkFromTurn: (PCodePeekTarget, String, Int?, String) -> Void
    /// Wake a closed/dormant/hosted session into a live interactive Peek without switching selection.
    let onWakeAndInteract: (PCodePeekTarget, PCodePeekWakeAction) -> Void
    let onOpen: (PCodePeekTarget) -> Void
    let onOpenAlongside: (PCodePeekTarget) -> Void

    /// The drawer is a piece of the sidebar, so everything in it is drawn on the sidebar's color.
    private var surfaceColors: PCodeSurfaceColors {
        guard placement.splitWidth != nil else { return windowColors }
        var colors = windowColors
        colors.background = PCodeChromeStyle.frameBackground(for: NSColor(windowColors.background))
        return colors
    }

    private var cardBackground: Color {
        let base = NSColor(surfaceColors.background)
        let target: NSColor = base.isLightColor ? .white : .white
        let fraction: CGFloat = base.isLightColor ? 0.04 : 0.05
        return Color(nsColor: base.blended(withFraction: fraction, of: target) ?? .windowBackgroundColor)
    }

    private var transcriptColorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    private var transcriptTheme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: NSColor(surfaceColors.background),
            foreground: NSColor(surfaceColors.foreground))
    }

    var hasSessionCard: Bool {
        guard let target = peek.target, target.taskTarget == nil else { return false }
        return showsBackdrop(for: target)
    }

    private func showsBackdrop(for target: PCodePeekTarget) -> Bool {
        if target.taskTarget != nil { return true }
        if target.isOpen, let paneID = target.paneID, resolveLivePane(paneID) != nil { return true }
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

        ZStack {
            if placement.splitWidth == nil, let target = peek.target, showsBackdrop(for: target) {
                Color.black.opacity(peek.pinned ? 0.28 : 0.14)
                    .animation(animation, value: peek.pinned)
                    .contentShape(Rectangle())
                    .onTapGesture { peek.dismiss() }
                    .transition(.opacity)
            }

            if let target = peek.target {
                if let taskTarget = target.taskTarget {
                    taskPeekView(taskTarget)
                        .transition(cardTransition)
                } else if target.isOpen, let paneID = target.paneID, let livePane = resolveLivePane(paneID) {
                    // Live panes own single AppKit views (`Ghostty.SurfaceView` or `session.editor`),
                    // so remove them synchronously on exit to avoid dual-mount during a fade-out
                    // when selecting that pane immediately after dismissing Peek.
                    livePeekView(target: target, pane: livePane)
                        .transition(
                            .asymmetric(
                                insertion: AnyTransition(cardTransition),
                                removal: .identity
                            )
                        )
                } else if !target.isOpen {
                    transcriptPeekView(target: target)
                        .transition(cardTransition)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(isOpen)
        .animation(animation, value: isOpen)
    }

    private var cardTransition: PCodePeekCardTransition {
        PCodeMotion.peekTransition(fromSidebar: placement.splitWidth != nil, reduceMotion: reduceMotion)
    }

    private func taskPeekView(_ taskTarget: PCodeTaskEditTarget) -> some View {
        floatingCard {
            PCodeTaskPeekCard(
                workspace: workspace,
                projectPath: taskTarget.projectPath,
                taskID: taskTarget.task.id,
                fallbackTask: taskTarget.task,
                onOpenDetail: { startInEditMode in
                    peek.dismiss(restoreFocus: false)
                    let latest = workspace.resources.taskBoard.tasks(for: taskTarget.projectPath)
                        .first(where: { $0.id == taskTarget.task.id }) ?? taskTarget.task
                    workspace.editingTask = PCodeTaskEditTarget(
                        projectPath: taskTarget.projectPath,
                        task: latest,
                        startInEditMode: startInEditMode
                    )
                },
                onDismiss: { restoreFocus in
                    peek.dismiss(restoreFocus: restoreFocus)
                },
                onEngage: { peek.engage() }
            )
            .id(taskTarget.id)
            .pcodeWebLinks(.init(workspace: workspace, projectPath: taskTarget.projectPath))
            .pcodeGhostty(ghostty)
        }
        .environment(\.colorScheme, transcriptColorScheme)
    }

    /// Keep the gutters outside the hover region so stopping there dismisses a passive Peek.
    private func floatingCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let drawer = placement.splitWidth != nil
        let isDark = transcriptColorScheme == .dark
        let radius = drawer ? PCodePeekStyle.drawerCornerRadius : 12
        // Tuck the drawer's leading corners and edge under the sidebar, which draws above it.
        // Rounding only two corners instead would cost a mask layer over the live transcript.
        let tucked = drawer && joinsSidebar ? radius : 0
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return content()
            // The drawer keeps its own width: `placed` stops sizing the overlay the moment Peek
            // is dismissed, while a closing drawer is still fading out.
            .frame(width: placement.splitWidth)
            .frame(maxWidth: Self.cardMaxWidth, maxHeight: .infinity)
            .padding(.leading, tucked)
            .clipShape(shape)
            .background(
                shape
                    .fill(surfaceColors.background)
                    .shadow(
                        color: .black.opacity(drawer ? (isDark ? 0.55 : 0.2) : 0.42),
                        radius: drawer ? 16 : 24, x: drawer ? 5 : 0, y: drawer ? 3 : 10)
            )
            .overlay {
                if drawer {
                    shape.strokeBorder(PCodeChromeStyle.panelBorderColor(isDark: isDark), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .leading) {
                // The outline's own leading edge is under the sidebar; this is the seam between
                // two surfaces of the same color.
                if tucked > 0 {
                    PCodeChromeStyle.panelBorderColor(isDark: isDark)
                        .frame(width: 1)
                        .padding(.leading, tucked)
                        .allowsHitTesting(false)
                }
            }
            .padding(.leading, -tucked)
            .contentShape(Rectangle())
            .onHover { peek.overlayHoverChanged($0) }
            .padding(.horizontal, drawer ? 0 : sideInset)
            .padding(.vertical, Self.cardVerticalInset)
            .padding(.trailing, drawer ? 0 : placement.trailingReserve)
            .frame(maxWidth: .infinity, alignment: drawer ? .leading : .center)
    }

    private func livePeekView(target: PCodePeekTarget, pane: PCodeSessionPane) -> some View {
        floatingCard {
            livePeekCard(target: target, pane: pane)
                .environment(\.pcodeSurfaceColors, surfaceColors)
        }
    }

    private func livePeekCard(target: PCodePeekTarget, pane: PCodeSessionPane) -> some View {
        if !peek.pinned {
            pane.composer.clearPendingFocus()
        }
        let paneView = PCodeSessionPaneView(
            pane: pane,
            showInspector: false,
            interactive: true,
            onInteract: { peek.engage() }
        )
        .id(pane.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
        .environment(\.pcodeTranscriptPausePolicy, .peek)
        .onAppear {
            // Wait for the parked transcript to move into the card. A quick promotion
            // may already have returned it to the main pane by then.
            DispatchQueue.main.async { [weak pane] in
                guard let pane, let view = pane.transcriptScrollView, view.pausePolicy == .peek else { return }
                view.transcriptDocumentView.openPeek(running: pane.composer.isBusy || pane.activity == .running)
            }
        }

        // Directly interactive in Peek (quick message without switching).
        return VStack(spacing: 0) {
            peekHeader(target: target) {
                PCodeLivePeekTitle(pane: pane, workspace: workspace)
            } status: { showsWords in
                PCodeWorkTitleStatus(
                    pane: pane, workspace: workspace, inPeek: true, showsWords: showsWords,
                    onShow: { peek.engage() })
            }
            paneView
        }
    }

    /// Header row of a session Peek card: what the session changed, its name, then the open and
    /// close buttons.
    private func peekHeader<Title: View, Status: View>(
        target: PCodePeekTarget,
        @ViewBuilder title: @escaping () -> Title,
        @ViewBuilder status: @escaping (_ showsWords: Bool) -> Status
    ) -> some View {
        let isDark = transcriptColorScheme == .dark
        let drawer = placement.splitWidth != nil
        return VStack(spacing: 0) {
            PCodePeekHeader(
                workspace: workspace, target: target, pinned: peek.pinned, showsBadge: drawer,
                cardBackground: cardBackground,
                onOpen: { onOpen(target) }, onOpenAlongside: { onOpenAlongside(target) },
                onClose: { peek.dismiss() }, title: title, status: status)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(drawer ? 0 : (isDark ? 0.04 : 0.025)))

            Divider().overlay(Color.primary.opacity(isDark ? 0.11 : 0.09))
        }
        .background(surfaceColors.background)
        .environment(\.colorScheme, transcriptColorScheme)
    }

    private func transcriptPeekView(target: PCodePeekTarget) -> some View {
        floatingCard {
            PCodeClosedSessionPeekCard(
                target: target,
                state: peek.state,
                theme: transcriptTheme,
                colorScheme: transcriptColorScheme,
                typography: typography,
                header: {
                    peekHeader(target: target) {
                        PCodePeekTitle(title: target.title)
                    } status: { showsWords in
                        if let sessionID = target.sessionID, !sessionID.isEmpty {
                            PCodeClosedWorkStatus(
                                sessionID: sessionID, directory: target.directory, workspace: workspace,
                                showsWords: showsWords, onShow: { peek.engage() })
                        }
                    }
                },
                onForkFromTurn: { turnID, turnNumber, excerpt in
                    onForkFromTurn(target, turnID, turnNumber, excerpt)
                },
                onWake: { action in
                    onWakeAndInteract(target, action)
                },
                workspace: workspace
            )
            .id(target.sessionID ?? target.title)
            .environment(\.pcodeSurfaceColors, surfaceColors)
            .pcodeWebLinks(.init(workspace: workspace, projectPath: target.info?.normalizedProjectPath ?? target.directory))
            .pcodeGhostty(ghostty)
        }
    }
}

/// Unified closed/dormant session Peek card: renders the settled journal with the exact same
/// `PCodeTranscriptScrollView` + `PCodeTranscriptEventReducer` pipeline as live panes, plus
/// a disk-seeded `PCodeClosedSessionComposerTray` that lazily wakes `pcode` on interaction.
private struct PCodeClosedSessionPeekCard<Header: View>: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let target: PCodePeekTarget
    let state: PCodePeekController.LoadState
    let theme: PCodeTranscriptTheme
    let colorScheme: ColorScheme
    let typography: PCodeTypography
    @ViewBuilder let header: () -> Header
    let onForkFromTurn: (String, Int?, String) -> Void
    let onWake: (PCodePeekWakeAction) -> Void
    var workspace: PCodeWorkspace? = nil

    @State private var showsThinking: Bool? = nil
    /// The reader left the result to read the transcript.
    @State private var readsTranscript = false

    private var currentSeed: PCodeSessionSeed {
        switch state {
        case .loading(let seed): return seed
        case .preview(_, let seed): return seed
        case .loaded(let preview): return preview.seed
        case .failed(_, let seed): return seed
        case .idle:
            return PCodeSessionSeed.load(
                directory: target.directory,
                projectPath: target.info?.projectPath,
                info: target.info
            )
        }
    }

    private var currentPlan: [PCodePlanItem] {
        switch state {
        case .preview(let digest, _): return digest.plan
        case .loaded(let preview): return preview.journal.plan
        case .idle, .loading, .failed: return []
        }
    }

    /// What the narrow result draws from, while the reader hasn't left it for the transcript.
    private var resultDigest: PCodePeekDigest? {
        // A search match is somewhere in the transcript, not necessarily in its result.
        guard !readsTranscript, target.searchMatch == nil else { return nil }
        switch state {
        case .preview(let digest, _): return digest.hasAnswer ? digest : nil
        case .loaded(let preview): return preview.digest.flatMap { $0.hasAnswer ? $0 : nil }
        case .idle, .loading, .failed: return nil
        }
    }

    private var effectiveShowThinking: Bool {
        showsThinking ?? currentSeed.showThinking
    }

    var body: some View {
        VStack(spacing: 0) {
            header()

            ZStack(alignment: .bottom) {
                transcriptRegion

                LinearGradient(
                    colors: [
                        surfaceColors.background.opacity(0),
                        surfaceColors.background,
                    ],
                    startPoint: .top,
                    endPoint: .bottom)
                    .frame(height: 14)
                    .allowsHitTesting(false)
            }
            .zIndex(0)

            PCodeClosedSessionComposerTray(
                seed: currentSeed,
                sessionID: target.sessionID,
                plan: currentPlan,
                showsThinking: effectiveShowThinking,
                onToggleThinking: {
                    showsThinking = !effectiveShowThinking
                },
                onWake: onWake
            )
            .zIndex(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
        .environment(\.colorScheme, colorScheme)
    }

    /// The narrow result first; the whole transcript is one click away. One branch for both
    /// states that have a digest, so what the reader opened stays open as the rest arrives.
    @ViewBuilder
    private var transcriptRegion: some View {
        if let digest = resultDigest, let workspace, let sessionID = target.sessionID, !sessionID.isEmpty {
            PCodeClosedPeekResultView(
                sessionID: sessionID, digest: digest, directory: target.directory,
                workspace: workspace, theme: theme, onShowTranscript: { readsTranscript = true })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            fullTranscriptRegion
        }
    }

    @ViewBuilder
    private var fullTranscriptRegion: some View {
        switch state {
        case .idle, .loading, .preview:
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading transcript…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message, _):
            VStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loaded(let preview) where preview.journal.events.isEmpty:
            VStack(spacing: 6) {
                Text("No turns recorded yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loaded(let preview):
            settledTranscript(preview)
        }
    }

    private func settledTranscript(_ preview: PCodePeekController.ClosedPreview) -> some View {
        PCodePeekSettledTranscriptView(
            sessionID: target.sessionID ?? "",
            journal: preview.journal,
            searchMatch: target.searchMatch,
            theme: theme,
            typography: typography,
            showThinking: effectiveShowThinking,
            onForkSessionFromTurn: onForkFromTurn
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// `NSViewRepresentable` driving `PCodeTranscriptScrollView` with `PCodeTranscriptEventReducer`
/// for closed/dormant Peek cards, giving 1:1 visual parity with live panes (thinking, diffs,
/// nested tool groups, shell results, active `/tree` branch) with zero host process.
private struct PCodePeekSettledTranscriptView: NSViewRepresentable {
    let sessionID: String
    let journal: PCodeSettledJournal
    let searchMatch: PCodeSearchMatch?
    let theme: PCodeTranscriptTheme
    let typography: PCodeTypography
    let showThinking: Bool
    let onForkSessionFromTurn: ((String, Int?, String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func applyJournal(to doc: PCodeTranscriptDocumentView) {
        if let prepared = journal.prepared {
            doc.setPreparedHistory(prepared, showThinking: showThinking, pinToBottom: true)
        } else {
            doc.setItems([], pinToBottom: true)
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            reducer.loadHistory(journal.events, showThinking: showThinking)
            doc.scrollToBottomAndPin()
        }
        // Open on the search's match, or else on the last answer, once the card has a size.
        if let searchMatch, doc.revealSearchMatch(searchMatch) { return }
        doc.revealLatestAnswer()
    }

    func makeNSView(context: Context) -> PCodeTranscriptScrollView {
        let scrollView = PCodeTranscriptScrollView(typography: typography, theme: theme)
        let doc = scrollView.transcriptDocumentView
        doc.focusesOnClick = false
        // Peek is a transient preview; mounting + overscan already measures rows scrolled into view.
        doc.offscreenMeasureRadius = 0
        doc.following.holdsAtAnswers = true
        doc.webLinks = context.environment.pcodeWebLinks
        doc.menus.onForkSessionFromTurn = onForkSessionFromTurn
        applyJournal(to: doc)
        context.coordinator.lastSessionID = sessionID
        context.coordinator.lastJournalID = journal.id
        context.coordinator.lastSearchMatch = searchMatch
        context.coordinator.lastTheme = theme
        context.coordinator.lastTypographySnapshot = typography.snapshot
        context.coordinator.lastShowThinking = showThinking
        return scrollView
    }

    func updateNSView(_ nsView: PCodeTranscriptScrollView, context: Context) {
        let coord = context.coordinator
        let doc = nsView.transcriptDocumentView
        doc.webLinks = context.environment.pcodeWebLinks
        doc.menus.onForkSessionFromTurn = onForkSessionFromTurn
        let snap = typography.snapshot
        if coord.lastTheme != theme || coord.lastTypographySnapshot != snap {
            coord.lastTheme = theme
            coord.lastTypographySnapshot = snap
            doc.updateAppearance(typography: snap, theme: theme)
            nsView.applyTheme(theme)
        }
        if coord.lastSessionID != sessionID || coord.lastJournalID != journal.id {
            coord.lastSessionID = sessionID
            coord.lastJournalID = journal.id
            coord.lastSearchMatch = searchMatch
            coord.lastShowThinking = showThinking
            applyJournal(to: doc)
            return
        }
        if coord.lastShowThinking != showThinking {
            coord.lastShowThinking = showThinking
            doc.setShowThinking(showThinking, animate: false)
        }
        if coord.lastSearchMatch != searchMatch {
            coord.lastSearchMatch = searchMatch
            if let searchMatch { doc.revealSearchMatch(searchMatch) }
        }
    }

    final class Coordinator {
        var lastSessionID: String = ""
        var lastJournalID: UUID?
        var lastSearchMatch: PCodeSearchMatch?
        var lastTheme: PCodeTranscriptTheme?
        var lastTypographySnapshot: PCodeTypographySnapshot?
        var lastShowThinking: Bool = false
    }
}

/// The peeked session's name, on one line. The full name is its tooltip, for when it is cut off.
private struct PCodePeekTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(title)
            .accessibilityAddTraits(.isHeader)
    }
}

/// `PCodePeekTitle` for an open session. Observes the pane and saved sessions so `/rename`
/// and auto-titling update the name while the Peek is showing without invalidating the overlay.
private struct PCodeLivePeekTitle: View {
    @ObservedObject var pane: PCodeSessionPane
    let workspace: PCodeWorkspace
    /// An open session is always in its published slice, so a new saved name reaches it.
    @ObservedObject private var history: PCodeHistoryStore

    init(pane: PCodeSessionPane, workspace: PCodeWorkspace) {
        self.pane = pane
        self.workspace = workspace
        history = workspace.resources.sessionHistory
    }

    var body: some View {
        PCodePeekTitle(title: workspace.displayTitle(for: pane))
    }
}

/// Names the drawer for what it is.
struct PCodePeekBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "eye").font(.system(size: 9.5, weight: .semibold))
            Text("Peek").font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 2)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Peek")
    }
}

/// Compact icon button shared by live and saved session peeks.
struct PCodePeekIconButton<Icon: View>: View {
    let help: String
    let accessibilityLabel: String
    let cardBackground: Color
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let fillOpacity: Double = hovered ? (isDark ? 0.14 : 0.10) : (isDark ? 0.06 : 0.04)
        let strokeOpacity: Double = hovered ? (isDark ? 0.24 : 0.18) : (isDark ? 0.13 : 0.10)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: action) {
            icon()
                .foregroundStyle(hovered ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(
                    ZStack {
                        cardBackground
                        Color.primary.opacity(fillOpacity)
                    }
                    .clipShape(shape)
                )
                .overlay(shape.strokeBorder(Color.primary.opacity(strokeOpacity), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover {
            hovered = $0
            onHover($0)
        }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(help)
    }
}
