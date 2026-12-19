import AppKit
import Combine
import Foundation

/// One scheduled prompt, as `pcode schedules` (`src/pcode/schedules.py`) wrote it.
///
/// The app only reads these files. It never writes one and never works out a run time:
/// every change is a `pcode schedules ...` command, so the rule grammar and the clock
/// arithmetic exist once, in Python.
struct PCodeSchedule: Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    /// The prompt each run sends: the file's Markdown body.
    var prompt: String = ""
    /// Canonical rule text ("every 2h", "daily 09:00", ...), in `timezone`.
    var rule: String = ""
    var timezone: String = ""
    var enabled: Bool = true
    var model: String = ""
    var effort: String = ""
    var worktree: Bool = true
    var sandbox: Bool = false
    var maxMinutes: Int = PCodeScheduleStore.defaultMaxMinutes
    /// Set: each run sends the prompt to this session instead of starting one.
    var sessionID: String = ""
    var nextRun: String = ""
    var lastRun: String = ""
    var lastStatus: String = ""
    var lastError: String = ""
    var lastSessionID: String = ""
    /// Session IDs of past runs, newest first.
    var runs: [String] = []
    var runCount: Int = 0
    var maxRuns: Int = 0
    var expiresAt: String = ""
    /// "user", or the session that created it.
    var createdBy: String = "user"
    var createdAt: String = ""
    var updatedAt: String = ""
    /// Not in the file: a live process holds this schedule's run claim (`PCodeScheduleStore.list`).
    var claimed: Bool = false

    /// Reserved by pcode.work_wake, even if the file's other fields change.
    var isWorkWake: Bool { id.hasPrefix("wake-") }

    /// A temporary check-in doesn't make the target a scheduled session.
    var badgeSessionIDs: [String] { isWorkWake ? [] : runs + [sessionID] }

    var nextRunDate: Date? { PCodeScheduleStore.parseStamp(nextRun) }

    /// The zone the rule's clock times are in; the system's when the file names none (or a bad one).
    var timeZone: TimeZone { TimeZone(identifier: timezone) ?? .current }

    /// It will not run again on its own and resuming would not help: it ran its one time,
    /// reached its run limit, or passed its end date.
    func hasEnded(now: Date = Date()) -> Bool {
        guard !enabled else { return false }
        if lastStatus == "expired" || lastStatus == "missed" { return true }
        if maxRuns > 0, runCount >= maxRuns { return true }
        if rule.hasPrefix("once "), runCount > 0 { return true }
        if let expires = PCodeScheduleStore.parseStamp(expiresAt), expires <= now { return true }
        return false
    }

    var hasEnded: Bool { hasEnded(now: Date()) }

    /// What the sidebar's status mark shows for the last run.
    enum RunState: Equatable {
        case none
        case running
        case completed
        /// Failed, timed out, missed or interrupted: `detail` is the tooltip.
        case problem(String)
    }

    var runState: RunState {
        switch lastStatus {
        case "running":
            // A follower that died (a reboot, a kill) leaves "running" behind until the next tick.
            return claimed ? .running : .problem("The run was interrupted before it finished.")
        case "completed":
            return .completed
        case "failed", "timeout", "missed":
            let fallback: String
            switch lastStatus {
            case "timeout" where isWorkWake: fallback = "Stopped waiting for the check-in; see the session."
            case "timeout": fallback = "The run took longer than its time limit and was stopped."
            case "missed": fallback = "It was not run: nothing was running when it was due."
            default: fallback = "The last run failed."
            }
            return .problem(lastError.isEmpty ? fallback : lastError)
        default:
            return .none
        }
    }
}

/// Read-only access to the schedule files, matching `pcode.schedules` (verified against
/// the shared fixtures in `tests/data/schedule_cases.json`).
enum PCodeScheduleStore {
    static let defaultMaxMinutes = 60

    static func schedulesRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["PCODE_SCHEDULE_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state).appendingPathComponent("pcode/schedules")
    }

    /// `<root>/<project-key>`, keyed by the project's main checkout exactly as tasks are.
    static func projectDirectory(
        for projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let resolved = PCodeTaskStore.resolveMainCheckout(for: projectPath)
        let baseRoot = root ?? schedulesRoot(environment: environment)
        return baseRoot.appendingPathComponent(PCodeTaskStore.projectKey(for: resolved))
    }

    // MARK: Parsing

    /// A stored UTC `yyyy-MM-ddTHH:mm:ssZ` timestamp.
    /// Uses value-type `Date.ISO8601FormatStyle` (thread-safe across concurrent callers).
    static func parseStamp(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return try? Date.ISO8601FormatStyle().parse(text)
    }

    private static func int(_ text: String?, default fallback: Int) -> Int {
        guard let text, let value = Int(text.trimmingCharacters(in: .whitespaces)) else { return fallback }
        return max(0, value)
    }

    static func parse(_ text: String, fallbackID: String = "") throws -> PCodeSchedule {
        let (pairs, body) = try PCodeTaskStore.splitFrontmatter(text, what: "Schedule")
        var fields: [String: String] = [:]
        for (key, value) in pairs {
            fields[key] = value
        }
        let declared = fields["id"] ?? ""
        let id = declared.isEmpty ? fallbackID.trimmingCharacters(in: .whitespaces) : declared
        guard PCodeTaskStore.isValidTaskID(id) else {
            throw PCodeTaskStoreError.invalidID(id)
        }
        let title = fields["title"] ?? ""
        guard !title.isEmpty else {
            throw PCodeTaskStoreError.emptyTitle
        }
        func flag(_ key: String, default fallback: Bool) -> Bool {
            fields[key].map { $0.lowercased() == "true" } ?? fallback
        }
        func string(_ key: String) -> String { fields[key] ?? "" }
        let createdBy = string("created_by")
        return PCodeSchedule(
            id: id,
            title: title,
            prompt: body,
            rule: string("rule"),
            timezone: string("timezone"),
            enabled: flag("enabled", default: true),
            model: string("model"),
            effort: string("effort"),
            worktree: flag("worktree", default: true),
            sandbox: flag("sandbox", default: false),
            maxMinutes: int(fields["max_minutes"], default: defaultMaxMinutes),
            sessionID: string("session_id"),
            nextRun: string("next_run"),
            lastRun: string("last_run"),
            lastStatus: string("last_status"),
            lastError: string("last_error"),
            lastSessionID: string("last_session_id"),
            runs: (fields["runs"] ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            runCount: int(fields["run_count"], default: 0),
            maxRuns: int(fields["max_runs"], default: 0),
            expiresAt: string("expires_at"),
            createdBy: createdBy.isEmpty ? "user" : createdBy,
            createdAt: string("created_at"),
            updatedAt: string("updated_at")
        )
    }

    // MARK: Reading

    /// Every project with a schedule store on disk (`<root>/*/.project`), matching `known_projects`.
    static func knownProjects(
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let baseRoot = root ?? schedulesRoot(environment: environment)
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: baseRoot, includingPropertiesForKeys: nil
        ) else {
            return []
        }
        var found: [String] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let marker = dir.appendingPathComponent(".project")
            guard let raw = try? String(contentsOf: marker, encoding: .utf8) else { continue }
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { found.append(path) }
        }
        return found
    }

    /// A project's schedules, oldest first (the order `pcode schedules list` prints).
    static func list(
        projectPath: String,
        root: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [PCodeSchedule] {
        list(in: projectDirectory(for: projectPath, root: root, environment: environment))
    }

    /// The schedules in a project directory already resolved by `projectDirectory`.
    static func list(in dir: URL) -> [PCodeSchedule] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var found: [PCodeSchedule] = []
        var seenIDs = Set<String>()
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if url.lastPathComponent.hasPrefix(".") || url.pathExtension != "md" { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  var schedule = try? parse(text, fallbackID: stem),
                  seenIDs.insert(schedule.id).inserted
            else { continue }
            if schedule.lastStatus == "running" {
                schedule.claimed = isClaimed(id: schedule.id, directory: dir)
            }
            found.append(schedule)
        }
        return found.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// True while the process running schedule `id` is alive (`<dir>/.claims/<id>.json`).
    /// Unlike a task's claim, one that cannot be read is not held: `pcode` publishes it whole.
    static func isClaimed(id: String, directory: URL) -> Bool {
        guard PCodeTaskStore.isValidTaskID(id) else { return false }
        return PCodeTaskStore.isLiveClaim(
            at: directory.appendingPathComponent(".claims/\(id).json"), unreadableGrace: 0)
    }

    // MARK: Labels

    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    /// "Mon 09:00" and "Dec 14" for a moment, as read on a clock in `zone`.
    private static func clockTexts(_ date: Date, zone: TimeZone) -> (weekdayTime: String, monthDay: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
        let weekday = weekdays[((parts.weekday ?? 1) - 1) % 7]
        let month = months[((parts.month ?? 1) - 1) % 12]
        return (
            String(format: "%@ %02d:%02d", weekday, parts.hour ?? 0, parts.minute ?? 0),
            "\(month) \(parts.day ?? 1)"
        )
    }

    /// When a schedule next runs, short enough for a sidebar row: "in 20 m", "in 3 h",
    /// "Mon 09:00", "Dec 14"; "Paused" or "Ended" when it will not.
    static func nextRunLabel(_ schedule: PCodeSchedule, now: Date = Date(), zone: TimeZone = .current) -> String {
        guard schedule.enabled else { return schedule.hasEnded(now: now) ? "Ended" : "Paused" }
        guard let next = schedule.nextRunDate else { return "" }
        let seconds = next.timeIntervalSince(now)
        if seconds <= 0 { return "due" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "in \(minutes) m" }
        // Past half a day a clock time says more than a count of hours.
        if seconds < 12 * 3600 { return "in \(max(1, Int(seconds / 3600))) h" }
        let texts = clockTexts(next, zone: zone)
        return seconds < 7 * 86_400 ? texts.weekdayTime : texts.monthDay
    }

    /// The row's tooltip: the rule in words, the exact next time, and any failure reason.
    static func detail(_ schedule: PCodeSchedule, now: Date = Date(), zone: TimeZone = .current) -> String {
        var parts = [PCodeScheduleRule(text: schedule.rule)?.summary ?? schedule.rule]
        if let next = schedule.nextRunDate, schedule.enabled {
            let texts = clockTexts(next, zone: zone)
            parts.append("Next: \(texts.monthDay), \(texts.weekdayTime)")
        } else if !schedule.enabled {
            parts.append(schedule.hasEnded(now: now) ? "Ended" : "Paused")
        }
        if case .problem(let reason) = schedule.runState {
            parts.append(reason)
        }
        if schedule.isWorkWake { parts.append("Click to open the check-in session.") }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: Old runs

    /// How many of a schedule's newest runs stay in the sidebar.
    static let runsKeptInSidebar = 5

    /// Run sessions past each schedule's newest `keep` that may be archived, oldest last.
    /// `canArchive` says whether a session is settled: not working, unread, failed or flagged.
    /// A schedule that sends to one existing session has no runs of its own, and a session
    /// any schedule still counts among its newest is left alone.
    static func runsToArchive(
        _ schedules: [PCodeSchedule],
        keep: Int = runsKeptInSidebar,
        canArchive: (String) -> Bool
    ) -> [String] {
        var kept = Set<String>()
        for schedule in schedules {
            if !schedule.sessionID.isEmpty { kept.insert(schedule.sessionID) }
            kept.formUnion(schedule.runs.prefix(schedule.sessionID.isEmpty ? keep : schedule.runs.count))
        }
        var result: [String] = []
        var seen = Set<String>()
        for schedule in schedules where schedule.sessionID.isEmpty {
            for id in schedule.runs.dropFirst(keep)
            where !kept.contains(id) && seen.insert(id).inserted && canArchive(id) {
                result.append(id)
            }
        }
        return result
    }

    // MARK: Commands

    /// `pcode schedules` arguments for what the add/edit sheet holds. Editing `original` sends
    /// only what differs from `initial`, the draft the sheet opened with: a rule that is sent is
    /// re-timed from now, and an unchanged one-shot already in the past would be refused.
    static func saveArguments(
        _ draft: PCodeScheduleDraft,
        editing original: (schedule: PCodeSchedule, initial: PCodeScheduleDraft)?,
        projectPath: String
    ) -> [String] {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = draft.rule.text
        let expires = draft.expires ?? ""
        var arguments = ["schedules"]
        // `--key=value` throughout, so text starting with "-" is never read as an option.
        if let (schedule, initial) = original {
            arguments += ["update", schedule.id]
            let initialTitle = initial.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialPrompt = initial.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != initialTitle { arguments.append("--title=\(title)") }
            if rule != initial.rule.text { arguments.append("--rule=\(rule)") }
            if prompt != initialPrompt { arguments.append("--prompt=\(prompt)") }
            if schedule.sessionID.isEmpty {
                if draft.model != initial.model { arguments.append("--model=\(draft.model)") }
                if draft.effort != initial.effort { arguments.append("--effort=\(draft.effort)") }
                if draft.worktree != initial.worktree {
                    arguments.append(draft.worktree ? "--worktree" : "--no-worktree")
                }
            }
            if draft.sandbox != initial.sandbox { arguments.append(draft.sandbox ? "--sandbox" : "--no-sandbox") }
            if draft.maxMinutes != initial.maxMinutes { arguments.append("--max-minutes=\(draft.maxMinutes)") }
            if draft.expires != initial.expires { arguments.append("--expires=\(expires)") }
        } else {
            arguments += ["add", "--rule=\(rule)", "--prompt=\(prompt)"]
            if draft.sessionID.isEmpty {
                if !draft.model.isEmpty { arguments.append("--model=\(draft.model)") }
                if !draft.effort.isEmpty { arguments.append("--effort=\(draft.effort)") }
                if !draft.worktree { arguments.append("--no-worktree") }
            } else {
                arguments.append("--session=\(draft.sessionID)")
            }
            if draft.sandbox { arguments.append("--sandbox") }
            if draft.maxMinutes != defaultMaxMinutes { arguments.append("--max-minutes=\(draft.maxMinutes)") }
            if !expires.isEmpty { arguments.append("--expires=\(expires)") }
        }
        arguments += ["--json", "-C", projectPath]
        // The title is positional: after "--", so one starting with "-" is still a title.
        if original == nil, !title.isEmpty { arguments += ["--", title] }
        return arguments
    }

    /// The reason in a failed command's output (`pcode schedules: <reason>`), for showing as is.
    static func failureReason(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let prefix = "pcode schedules: "
        if let line = lines.last(where: { $0.hasPrefix(prefix) }) {
            return String(line.dropFirst(prefix.count))
        }
        return lines.last(where: { !$0.isEmpty }) ?? "pcode schedules failed."
    }
}

// MARK: - Rules

/// A schedule's rule as the sheet's controls hold it. `text` is the canonical form
/// `pcode schedules` stores; `init(text:)` reads one back. Nothing here works out a time.
struct PCodeScheduleRule: Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case once, every, daily, weekly
        var id: String { rawValue }
        var label: String {
            switch self {
            case .once: return "Once"
            case .every: return "Every…"
            case .daily: return "Daily"
            case .weekly: return "Weekly"
            }
        }
    }

    enum Unit: String, CaseIterable, Identifiable, Sendable {
        case minutes = "m", hours = "h", days = "d"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .minutes: return "minutes"
            case .hours: return "hours"
            case .days: return "days"
            }
        }
    }

    static let dayNames = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
    static let dayLabels = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    var kind: Kind = .daily
    /// `every`: how many `unit`s apart.
    var count: Int = 1
    var unit: Unit = .hours
    /// `daily`, `weekly` and `once`: the wall-clock time.
    var hour: Int = 9
    var minute: Int = 0
    /// `weekly`: Monday is 0.
    var days: Set<Int> = [0]
    /// `once`: the wall-clock day.
    var year: Int = 2026
    var month: Int = 1
    var day: Int = 1

    init() {}

    /// A stored canonical rule; nil for anything else (the sheet then starts from defaults).
    init?(text: String) {
        let words = text.split(separator: " ").map(String.init)
        guard let first = words.first, let kind = Kind(rawValue: first) else { return nil }
        self.kind = kind
        func clock(_ text: String) -> (Int, Int)? {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
                  (0...23).contains(hour), (0...59).contains(minute)
            else { return nil }
            return (hour, minute)
        }
        switch kind {
        case .every:
            guard words.count == 2, let unit = words[1].last.flatMap({ Unit(rawValue: String($0)) }),
                  let count = Int(words[1].dropLast()), count > 0
            else { return nil }
            (self.count, self.unit) = (count, unit)
        case .daily:
            guard words.count == 2, let time = clock(words[1]) else { return nil }
            (hour, minute) = time
        case .weekly:
            guard words.count == 3, let time = clock(words[2]) else { return nil }
            let indexes = words[1].split(separator: ",").map { Self.dayNames.firstIndex(of: String($0)) }
            guard !indexes.isEmpty, !indexes.contains(nil) else { return nil }
            days = Set(indexes.compactMap { $0 })
            (hour, minute) = time
        case .once:
            guard words.count == 2 else { return nil }
            let halves = words[1].split(separator: "T").map(String.init)
            guard halves.count == 2, let time = clock(halves[1]) else { return nil }
            let date = halves[0].split(separator: "-").map { Int($0) }
            guard date.count == 3, let year = date[0], let month = date[1], let day = date[2],
                  (1...12).contains(month), (1...31).contains(day)
            else { return nil }
            (self.year, self.month, self.day) = (year, month, day)
            (hour, minute) = time
        }
    }

    private var clockText: String { String(format: "%02d:%02d", hour, minute) }

    /// The canonical rule text (`pcode.schedules.Rule.text`).
    var text: String {
        switch kind {
        case .every:
            return "every \(max(1, count))\(unit.rawValue)"
        case .daily:
            return "daily \(clockText)"
        case .weekly:
            return "weekly \(days.sorted().map { Self.dayNames[$0] }.joined(separator: ",")) \(clockText)"
        case .once:
            return String(format: "once %04d-%02d-%02dT", year, month, day) + clockText
        }
    }

    /// The rule in words, for tooltips: "Every 2 hours", "Weekly on Mon, Fri at 09:00".
    var summary: String {
        switch kind {
        case .every:
            let name = count == 1 ? String(unit.label.dropLast()) : unit.label
            return count == 1 ? "Every \(name)" : "Every \(count) \(name)"
        case .daily:
            return "Daily at \(clockText)"
        case .weekly:
            return "Weekly on \(days.sorted().map { Self.dayLabels[$0] }.joined(separator: ", ")) at \(clockText)"
        case .once:
            return String(format: "Once on %04d-%02d-%02d at ", year, month, day) + clockText
        }
    }

    /// Why this rule cannot be saved yet, or nil. Only what the controls can get wrong;
    /// `pcode schedules` judges the rest (too frequent, already past).
    var problem: String? {
        if kind == .weekly, days.isEmpty { return "Choose at least one day." }
        if kind == .every, count < 1 { return "The interval must be at least 1." }
        return nil
    }

    /// The rule's wall-clock date and time as a `Date` a picker can edit. The picker only
    /// carries the numbers: `calendar` is the user's, whatever zone the schedule is in.
    func wallClock(calendar: Calendar = .current) -> Date {
        let components = DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute)
        return calendar.date(from: components) ?? Date()
    }

    mutating func setWallClock(_ date: Date, calendar: Calendar = .current) {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        year = parts.year ?? year
        month = parts.month ?? month
        day = parts.day ?? day
        hour = parts.hour ?? hour
        minute = parts.minute ?? minute
    }
}

/// Everything the add/edit sheet edits.
struct PCodeScheduleDraft: Equatable, Sendable {
    var title = ""
    var prompt = ""
    var rule = PCodeScheduleRule()
    var model = ""
    var effort = ""
    var worktree = true
    var sandbox = false
    var maxMinutes = PCodeScheduleStore.defaultMaxMinutes
    /// The last day it may run, `yyyy-MM-dd` in the schedule's zone; nil for no end.
    var expires: String?
    /// Set: runs send the prompt to this session.
    var sessionID = ""

    /// A new schedule: daily at the next full hour, or once at that hour for a one-shot.
    init(sessionID: String = "", now: Date = Date(), calendar: Calendar = .current) {
        self.sessionID = sessionID
        let nextHour = calendar.date(byAdding: .hour, value: 1, to: now) ?? now
        rule.setWallClock(nextHour, calendar: calendar)
        rule.minute = 0
        // `Calendar` counts Sunday as 1; the rule counts Monday as 0.
        rule.days = [(calendar.component(.weekday, from: nextHour) + 5) % 7]
    }

    init(_ schedule: PCodeSchedule, now: Date = Date(), calendar: Calendar = .current) {
        self.init(sessionID: schedule.sessionID, now: now, calendar: calendar)
        title = schedule.title
        prompt = schedule.prompt
        // A rule the controls cannot show keeps the defaults; saving sends a rule only if changed.
        if let stored = PCodeScheduleRule(text: schedule.rule) {
            let defaults = rule
            rule = stored
            // Keep sensible values in the controls the stored kind does not use.
            if stored.kind != .once { (rule.year, rule.month, rule.day) = (defaults.year, defaults.month, defaults.day) }
            if stored.kind != .weekly { rule.days = defaults.days }
            if stored.kind == .every { (rule.hour, rule.minute) = (defaults.hour, defaults.minute) }
        }
        model = schedule.model
        effort = schedule.effort
        worktree = schedule.worktree
        sandbox = schedule.sandbox
        maxMinutes = schedule.maxMinutes
        expires = Self.expiryDay(of: schedule)
    }

    /// The day `expires_at` falls on in the schedule's own zone, as `--expires` takes it.
    static func expiryDay(of schedule: PCodeSchedule) -> String? {
        guard let date = PCodeScheduleStore.parseStamp(schedule.expiresAt) else { return nil }
        return dayText(date, zone: schedule.timeZone)
    }

    static func dayText(_ date: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// A `yyyy-MM-dd` day as a `Date` (noon, in `calendar`) for a date picker.
    static func date(forDay text: String, calendar: Calendar = .current) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// Why this cannot be saved yet, or nil.
    func problem(requiresTitle: Bool = false) -> String? {
        if requiresTitle, title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a title."
        }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Write the prompt to send." }
        return rule.problem
    }

    var problem: String? { problem(requiresTitle: false) }

    /// Whether any saved field differs from `initial` (ignores unused rule subfields).
    func hasChanges(from initial: PCodeScheduleDraft) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines) != initial.title.trimmingCharacters(in: .whitespacesAndNewlines)
            || prompt.trimmingCharacters(in: .whitespacesAndNewlines) != initial.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            || rule.text != initial.rule.text
            || model != initial.model
            || effort != initial.effort
            || worktree != initial.worktree
            || sandbox != initial.sandbox
            || maxMinutes != initial.maxMinutes
            || expires != initial.expires
            || sessionID != initial.sessionID
    }
}

// MARK: - Directory Watcher

/// Watches each project's schedule directory so the sidebar and the ticker follow what
/// `pcode schedules` and its run followers write.
final class PCodeScheduleWatcher: PCodeProjectFilesWatcher<PCodeSchedule> {
    init(root: URL? = nil) {
        super.init(
            label: "pcode.schedule.watcher",
            root: root ?? PCodeScheduleStore.schedulesRoot(),
            directory: { PCodeScheduleStore.projectDirectory(for: $0, root: root) },
            list: { PCodeScheduleStore.list(in: $0) },
            discoverProjects: { PCodeScheduleStore.knownProjects(root: root) }
        )
    }
}

// MARK: - Ticker

/// What the ticker remembers between ticks.
struct PCodeScheduleTickState: Equatable {
    struct Attempt: Equatable {
        /// The `next_run` the schedule had when `run-due` was started for it.
        var due: String
        var at: Date
    }

    /// Stores (`storeKey`) with a `run-due` still running.
    var inFlight: Set<String> = []
    /// The last `run-due` per schedule, keyed by `PCodeScheduleTickPlan.attemptKey`.
    var attempts: [String: Attempt] = [:]
}

/// What one tick should do. Pure: `PCodeScheduleTicker` carries it out.
struct PCodeScheduleTickPlan: Equatable {
    /// Projects to run `pcode schedules run-due` for now.
    var projects: [String] = []
    /// `PCodeScheduleTickState.attempts` after this tick: this tick's added, stale ones dropped.
    var attempts: [String: PCodeScheduleTickState.Attempt] = [:]
    /// When to tick next: the earliest future run, or the end of a due schedule's retry wait.
    var nextWake: Date?
    /// Something is enabled, so the coarse safety timer should be running.
    var anyEnabled = false

    /// `run-due` returns at once and its follower moves `next_run` on a moment later, so a
    /// schedule still due at the same timestamp is not ticked again for this long.
    static let retryInterval: TimeInterval = 60

    static func attemptKey(store: String, schedule: String) -> String { "\(store)\n\(schedule)" }

    /// Which projects are due and when to look again.
    ///
    /// - `storeKey` maps a project path to its schedule directory, so two sidebar folders of
    ///   one repository are ticked once.
    static func make(
        schedules: [String: [PCodeSchedule]],
        state: PCodeScheduleTickState,
        now: Date,
        storeKey: (String) -> String = { $0 }
    ) -> PCodeScheduleTickPlan {
        var plan = PCodeScheduleTickPlan()
        var wakes: [Date] = []
        var seenStores = Set<String>()
        for project in schedules.keys.sorted() {
            let store = storeKey(project)
            guard seenStores.insert(store).inserted else { continue }
            var due: [(key: String, stamp: String)] = []
            var fresh = false
            for schedule in schedules[project] ?? [] where schedule.enabled {
                guard let next = schedule.nextRunDate else { continue }
                plan.anyEnabled = true
                guard next <= now else {
                    wakes.append(next)
                    continue
                }
                let key = attemptKey(store: store, schedule: schedule.id)
                due.append((key, schedule.nextRun))
                if let last = state.attempts[key], last.due == schedule.nextRun {
                    let waited = now.timeIntervalSince(last.at)
                    // A clock set back must not leave it waiting for the old time to come round.
                    if waited >= 0, waited < retryInterval {
                        plan.attempts[key] = last
                        wakes.append(last.at.addingTimeInterval(retryInterval))
                        continue
                    }
                }
                fresh = true
            }
            guard fresh else { continue }
            if state.inFlight.contains(store) {
                // Its `run-due` is still going: the ticker looks again when that returns.
                for item in due {
                    if let last = state.attempts[item.key], last.due == item.stamp { plan.attempts[item.key] = last }
                }
                continue
            }
            plan.projects.append(project)
            // One `run-due` starts everything due in the project.
            for item in due {
                plan.attempts[item.key] = .init(due: item.stamp, at: now)
            }
        }
        plan.nextWake = wakes.min()
        return plan
    }
}

/// Fires schedules: nothing in pcode is always running, so the app runs
/// `pcode schedules run-due` for each project with something due. It ticks on launch, on
/// wake, whenever the watched schedules change, at the earliest future `next_run`, and on
/// a coarse repeating timer (a one-shot timer set before sleep cannot be relied on).
/// Times are compared as wall-clock dates on every tick. Main thread only.
final class PCodeScheduleTicker {
    /// Runs `pcode schedules run-due` for a project off the main thread, then calls back on it.
    typealias Runner = (_ projectPath: String, _ done: @escaping () -> Void) -> Void

    static let safetyInterval: TimeInterval = 60

    private let runner: Runner
    private let now: () -> Date
    private var schedules: [String: [PCodeSchedule]] = [:]
    private var state = PCodeScheduleTickState()
    private var storeKeys: [String: String] = [:]
    private var wakeTimer: Timer?
    private var safetyTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    init(now: @escaping () -> Date = Date.init, runner: @escaping Runner) {
        self.runner = runner
        self.now = now
    }

    deinit {
        wakeTimer?.invalidate()
        safetyTimer?.invalidate()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    /// Start ticking on wake. The first tick comes with the first `update`.
    func start() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.tick()
        }
    }

    /// The watched schedules changed (or were first read).
    func update(_ schedules: [String: [PCodeSchedule]]) {
        self.schedules = schedules
        tick()
    }

    private func storeKey(_ project: String) -> String {
        if let known = storeKeys[project] { return known }
        let key = PCodeScheduleStore.projectDirectory(for: project).path
        storeKeys[project] = key
        return key
    }

    func tick() {
        let current = now()
        let plan = PCodeScheduleTickPlan.make(schedules: schedules, state: state, now: current, storeKey: storeKey)
        state.attempts = plan.attempts
        let planned = plan.projects.map { ($0, storeKey($0)) }
        for (_, store) in planned {
            state.inFlight.insert(store)
        }
        for (project, store) in planned {
            runner(project) { [weak self] in
                guard let self else { return }
                self.state.inFlight.remove(store)
                self.tick()
            }
        }
        wakeTimer?.invalidate()
        wakeTimer = nil
        if let wake = plan.nextWake {
            let delay = max(1, wake.timeIntervalSince(current))
            let timer = Timer(fire: Date().addingTimeInterval(delay), interval: 0, repeats: false) { [weak self] _ in
                self?.tick()
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            wakeTimer = timer
        }
        if plan.anyEnabled, safetyTimer == nil {
            let timer = Timer(timeInterval: Self.safetyInterval, repeats: true) { [weak self] _ in
                self?.tick()
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            safetyTimer = timer
        } else if !plan.anyEnabled, let timer = safetyTimer {
            timer.invalidate()
            safetyTimer = nil
        }
    }
}
