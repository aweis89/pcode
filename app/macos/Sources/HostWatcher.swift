import Combine
import Darwin
import Foundation

/// What a running session host says about itself in `hosts/<id>.json`
/// (`HostEntry` in `pcode.host_protocol`), as far as a workspace pane needs it.
struct HostStatus: Equatable {
    let hostID: String
    let pid: Int32
    let sessionID: String
    /// "starting", "idle" or "working" ("stopped" entries are never returned by `parse`).
    let state: String
    /// The session's name once it has one, else its first prompt.
    let title: String
    /// How the last finished turn ended: "", "done", "failed", "interrupted" or "cancelled".
    let outcome: String
    /// Finished turns so far: tells one failed turn from the next.
    let turns: Int
    /// A turn finished with no terminal attached. Always false while the pane's
    /// own pcode is attached, so the workspace keeps its own unseen tracking.
    let unseen: Bool
    /// The host is parked waiting on user input (approval, secret, picker, browser handoff).
    let waitingForUser: Bool
    /// The session's own commands still running, which can outlast its turn.
    let runningCommands: Int
    /// When the running turn last showed anything new, once the host calls it quiet
    /// (`pcode.quiet_watch`). Nil while updates arrive.
    let quietSince: Date?
    /// The session this one was forked from (`/fork`), if any.
    let forkedFrom: String?
    let updated: Double
    /// Where the session runs.
    let workspace: String

    init(
        hostID: String,
        pid: Int32,
        sessionID: String,
        state: String,
        title: String,
        outcome: String,
        turns: Int,
        unseen: Bool,
        updated: Double,
        waitingForUser: Bool = false,
        runningCommands: Int = 0,
        quietSince: Date? = nil,
        forkedFrom: String? = nil,
        workspace: String = ""
    ) {
        self.hostID = hostID
        self.pid = pid
        self.sessionID = sessionID
        self.state = state
        self.title = title
        self.outcome = outcome
        self.turns = turns
        self.unseen = unseen
        self.waitingForUser = waitingForUser
        self.runningCommands = runningCommands
        self.quietSince = quietSince
        self.forkedFrom = forkedFrom.flatMap { $0.isEmpty ? nil : $0 }
        self.updated = updated
        self.workspace = workspace
    }

    var isWorking: Bool { state == "working" }
    var isFailedOutcome: Bool { outcome == "failed" || outcome == "interrupted" }

    /// Parse one entry; nil for anything that isn't a usable, running-looking host
    /// of a session (no id, no session yet, bad pid, or a remembered stopped host).
    static func parse(_ data: Data) -> HostStatus? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hostID = obj["id"] as? String, PCode.valid(hostID, length: 1...64),
              let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0,
              let sessionID = obj["session_id"] as? String, !sessionID.isEmpty
        else { return nil }
        let state = (obj["state"] as? String) ?? ""
        guard state != "stopped", (obj["conductor"] as? Bool) != true else { return nil }
        return HostStatus(
            hostID: hostID,
            pid: pid,
            sessionID: sessionID,
            state: state,
            title: (obj["title"] as? String) ?? "",
            outcome: (obj["outcome"] as? String) ?? "",
            turns: (obj["turns"] as? NSNumber)?.intValue ?? 0,
            unseen: (obj["unseen"] as? Bool) ?? false,
            updated: (obj["updated"] as? NSNumber)?.doubleValue ?? 0,
            waitingForUser: (obj["waiting_for_user"] as? Bool) ?? false,
            runningCommands: max(0, (obj["running_commands"] as? NSNumber)?.intValue ?? 0),
            quietSince: (obj["quiet_since"] as? NSNumber).map(\.doubleValue)
                .flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
            forkedFrom: obj["forked_from"] as? String,
            workspace: (obj["workspace"] as? String) ?? "")
    }

    /// Remembered idle-stopped host metadata (`hosts/stopped/<session_id>.json`) for a host
    /// whose last turn finished unseen while no client was attached.
    struct StoppedUnseenEntry: Equatable {
        let hostID: String?
        let updated: Double
        let turns: Int?

        /// Token matching `Unread.hostUnseenToken` when both `hostID` and `turns` are present.
        var hostUnseenToken: String? {
            guard let hostID, !hostID.isEmpty, let turns else { return nil }
            return Unread.hostUnseenToken(hostID: hostID, turns: turns)
        }
    }

    private static func parseStoppedUnseenFile(
        _ file: URL,
        expectedSessionID: String,
        uid: uid_t
    ) -> StoppedUnseenEntry? {
        var st = stat()
        guard Darwin.lstat(file.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == uid,
              let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["state"] as? String) == "stopped",
              (obj["unseen"] as? Bool) == true,
              (obj["conductor"] as? Bool) != true,
              let sessionID = obj["session_id"] as? String,
              !sessionID.isEmpty,
              sessionID == expectedSessionID
        else { return nil }
        let hostID = (obj["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let updated = (obj["updated"] as? NSNumber)?.doubleValue ?? 0
        let turns = (obj["turns"] as? NSNumber)?.intValue
        return StoppedUnseenEntry(hostID: hostID, updated: updated, turns: turns)
    }

    /// Read a single session's remembered idle-stopped host file, if present and unseen.
    static func stoppedUnseenEntry(
        forSessionID sessionID: String,
        in directory: URL = SessionInfo.hostRoot
    ) -> StoppedUnseenEntry? {
        guard PCode.valid(sessionID, length: 1...64) else { return nil }
        let file = directory
            .appendingPathComponent("stopped", isDirectory: true)
            .appendingPathComponent("\(sessionID).json")
        return parseStoppedUnseenFile(file, expectedSessionID: sessionID, uid: Darwin.getuid())
    }

    /// Fresh live host entry for `sessionID` directly from `hosts/`, avoiding stale cache
    /// races with `HostWatcher`'s coalesced scan when applying external read marks.
    static func liveStatus(
        forSessionID sessionID: String,
        in directory: URL = SessionInfo.hostRoot
    ) -> HostStatus? {
        guard PCode.valid(sessionID, length: 1...64),
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
        else { return nil }
        let uid = Darwin.getuid()
        var matches: [HostStatus] = []
        for file in files where file.pathExtension == "json" {
            var st = stat()
            guard Darwin.lstat(file.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == uid,
                  let data = try? Data(contentsOf: file),
                  let status = HostStatus.parse(data),
                  status.hostID == file.deletingPathExtension().lastPathComponent,
                  status.sessionID == sessionID,
                  kill(status.pid, 0) == 0,
                  HostProcess.isPCodeOrHost(status.pid)
            else { continue }
            matches.append(status)
        }
        return HostStatus.bySession(matches)[sessionID]
    }

    /// Remembered idle-stopped hosts (`hosts/stopped/<session_id>.json`) whose last turn
    /// finished unseen while no client was attached.
    static func stoppedUnseen(in directory: URL = SessionInfo.hostRoot) -> [String: Double] {
        stoppedUnseenEntries(in: directory).mapValues(\.updated)
    }

    /// Remembered idle-stopped hosts (`hosts/stopped/<session_id>.json`) with their `hostID`,
    /// `updated` timestamp, and per-host `turns` count, so already-dismissed host turns stay read.
    static func stoppedUnseenEntries(
        in directory: URL = SessionInfo.hostRoot
    ) -> [String: StoppedUnseenEntry] {
        let stoppedDir = directory.appendingPathComponent("stopped", isDirectory: true)
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: stoppedDir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        let uid = Darwin.getuid()
        var result: [String: StoppedUnseenEntry] = [:]
        for file in files where file.pathExtension == "json" {
            let sessionID = file.deletingPathExtension().lastPathComponent
            guard let entry = parseStoppedUnseenFile(file, expectedSessionID: sessionID, uid: uid) else {
                continue
            }
            if let existing = result[sessionID], existing.updated >= entry.updated { continue }
            result[sessionID] = entry
        }
        return result
    }

    /// Key entries by session; if two claim one session, the latest write wins.
    static func bySession(_ statuses: [HostStatus]) -> [String: HostStatus] {
        var map: [String: HostStatus] = [:]
        for status in statuses where (map[status.sessionID]?.updated ?? -.infinity) < status.updated {
            map[status.sessionID] = status
        }
        return map
    }
}

/// Publishes every running host's `hosts/<id>.json`, keyed by session id.
///
/// Hosts write their entry with write-then-rename (`host_protocol._write`), so a
/// watch on the file itself would go stale after the first update; this watches
/// the directory, whose contents change on every such rename. Events are
/// coalesced and the (small) directory is rescanned off the main thread. A slow
/// poll backs it up for what makes no directory event: a host that died
/// without removing its entry, and the directory appearing later.
final class HostWatcher {
    static let shared = HostWatcher()

    @Published private(set) var statuses: [String: HostStatus] = [:]
    /// `statuses` is what a scan found, even if that was nothing.
    @Published private(set) var hasScanned = false

    private static let coalesce: DispatchTimeInterval = .milliseconds(30)
    private static let pollInterval: TimeInterval = 5

    private let directory: URL
    private let queue = DispatchQueue(label: "pcode.host.watcher", qos: .utility)
    // Below: touched only on `queue`.
    private var source: DispatchSourceFileSystemObject?
    private var scanPending = false
    private let entries = SnapshotCache<JournalStamp, HostStatus>()
    /// Pids already confirmed to be pcode hosts, so a rescan only needs `kill(pid, 0)`.
    private var verifiedPIDs = Set<Int32>()
    private var pollTimer: DispatchSourceTimer?

    init(directory: URL = SessionInfo.hostRoot) {
        self.directory = directory
        queue.async { [weak self] in self?.start() }
    }

    deinit {
        source?.cancel()
        pollTimer?.cancel()
    }

    private func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.openSourceIfNeeded()
            self?.scan()
        }
        timer.resume()
        pollTimer = timer
        openSourceIfNeeded()
        scan()
    }

    private func openSourceIfNeeded() {
        guard source == nil else { return }
        let fd = Darwin.open(directory.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let flags = source?.data, !flags.isDisjoint(with: [.delete, .rename]) {
                // The directory itself went away or moved: reopen on the next poll.
                source?.cancel()
                self.source = nil
            }
            self.scheduleScan()
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.source = source
    }

    private func scheduleScan() {
        guard !scanPending else { return }
        scanPending = true
        queue.asyncAfter(deadline: .now() + Self.coalesce) { [weak self] in
            guard let self else { return }
            self.scanPending = false
            self.scan()
        }
    }

    private func scan() {
        let alive = readEntries().filter(isAlive)
        verifiedPIDs.formIntersection(alive.map(\.pid))
        let map = HostStatus.bySession(alive)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.statuses != map { self.statuses = map }
            if !self.hasScanned { self.hasScanned = true }
        }
    }

    private func readEntries() -> [HostStatus] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let uid = Darwin.getuid()
        return files.compactMap { file in
            guard file.pathExtension == "json" else { return nil }
            var st = stat()
            guard Darwin.lstat(file.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == uid else { return nil }
            return entries.value(file.path, version: JournalStamp(stat: st)) {
                guard let data = try? Data(contentsOf: file),
                      let status = HostStatus.parse(data),
                      status.hostID == file.deletingPathExtension().lastPathComponent
                else { return nil }
                return status
            }
        }
    }

    private func isAlive(_ status: HostStatus) -> Bool {
        guard kill(status.pid, 0) == 0 else {
            verifiedPIDs.remove(status.pid)
            return false
        }
        if verifiedPIDs.contains(status.pid) { return true }
        // Alive and still a host, not a reused pid.
        guard HostProcess.isPCodeOrHost(status.pid) else { return false }
        verifiedPIDs.insert(status.pid)
        return true
    }
}

/// A workspace pane's title and activity: from its session host while one holds
/// the session, else from what pcode reports via its native composer or terminal (OSC 0 / OSC 9;4).
///
/// With a host, running, waiting-for-user, and failed outcomes come from the host
/// entry, overlaid with live composer/terminal signals (waiting on approval/trust,
/// `!command` running at the prompt, or a host connection/startup failure).
struct PaneStateResolver: Equatable {
    /// Tracks whether an actual model/command turn is in flight so pre-turn waiting prompts
    /// (such as folder trust `.needsTrust`) do not fire turn-started or turn-finished callbacks,
    /// while mid-turn waits (approvals, questions) keep the turn alive until it settles.
    struct TurnCycle: Equatable {
        struct Transition: Equatable {
            let started: Bool
            let finished: Bool
        }

        private(set) var turnInProgress = false

        /// Advance the turn cycle to `activity` and report whether a turn started or finished.
        /// Pass `isTrustPrompt: true` for pre-turn trust waits (`.needsTrust`) so they never
        /// fake a started/finished turn; real mid-turn waits (`isTrustPrompt: false`, e.g.
        /// attaching to an already-waiting host or fast approval) mark `turnInProgress = true`.
        mutating func advance(to activity: SessionPane.Activity, isTrustPrompt: Bool = false) -> Transition {
            switch activity {
            case .running:
                if !turnInProgress {
                    turnInProgress = true
                    return Transition(started: true, finished: false)
                }
                return Transition(started: false, finished: false)
            case .waiting:
                if !isTrustPrompt && !turnInProgress {
                    turnInProgress = true
                    return Transition(started: true, finished: false)
                }
                return Transition(started: false, finished: false)
            case .idle, .failed:
                if turnInProgress {
                    turnInProgress = false
                    return Transition(started: false, finished: true)
                }
                return Transition(started: false, finished: false)
            }
        }
    }

    var oscTitle = ""
    private(set) var oscActivity: SessionPane.Activity = .idle
    /// True only when `oscActivity == .running` started while the host was idle
    /// (a `!command` at the prompt), so a finished hosted turn never waits for
    /// `TabProgress`'s next 1s tick to leave `.running`.
    private(set) var oscStartedWhileHostIdle = false
    private(set) var host: HostStatus?
    /// The host's `turns` when the failed mark was explicitly dismissed; it stays down until another turn ends.
    private(set) var dismissedTurns: Int?

    mutating func setOSCActivity(_ activity: SessionPane.Activity) {
        if activity == .running {
            if oscActivity != .running {
                oscStartedWhileHostIdle = (host?.isWorking != true)
            }
        } else {
            oscStartedWhileHostIdle = false
        }
        oscActivity = activity
    }

    mutating func setHost(_ status: HostStatus?) {
        if status?.hostID != host?.hostID { dismissedTurns = nil }
        if status?.isWorking == true || status?.turns != host?.turns {
            oscStartedWhileHostIdle = false
        }
        host = status
    }

    /// Explicitly dismiss a failed/interrupted turn's mark (Clear Error or user action).
    mutating func dismissFailure() {
        if let host, !host.isWorking, host.isFailedOutcome {
            dismissedTurns = host.turns
        }
    }

    /// Undo an explicit failure dismissal (Restore Error).
    mutating func restoreFailure() {
        dismissedTurns = nil
    }

    var title: String {
        if let host, !host.title.isEmpty { return host.title }
        return oscTitle
    }

    var activity: SessionPane.Activity {
        if oscActivity == .waiting { return .waiting }
        guard let host else { return oscActivity }
        if host.waitingForUser { return .waiting }
        if host.isWorking || (oscActivity == .running && oscStartedWhileHostIdle) { return .running }
        if oscActivity == .failed { return .failed }
        if host.isFailedOutcome, dismissedTurns != host.turns { return .failed }
        return .idle
    }
}

/// Pure rules for deriving a sidebar row's status from on-disk session metadata
/// (`session.json` + `.lock`) overlaid with live host/pane state and user error acknowledgments.
enum SidebarStatus {
    /// Resolved sidebar status for one session row.
    struct Resolution: Equatable {
        /// Displayed activity (after applying any error acknowledgment).
        let activity: SessionPane.Activity
        /// Whether an underlying failed/incomplete state exists (even if acknowledged).
        let hasUnderlyingFailure: Bool
        /// Whether that failure is currently suppressed by user acknowledgment.
        let isFailureAcknowledged: Bool
        /// Short human-readable explanation for tooltips and inline banners when failed.
        let failureReason: String?
        /// The `notify_user` flag a `.waiting` row is waiting on, so its status mark can
        /// say which kind it is. Nil while running or failed, which outrank it.
        var attention: SessionAttention? = nil
        /// Nothing is paused for the user: only `attention` keeps the row waiting.
        var waitsOnFlagOnly = false
        /// Commands still running after the turn ended. Zero unless `activity` is `.idle`:
        /// the turn is over, but the session isn't finished until they are.
        var runningCommands = 0
        /// A running turn that has shown nothing new for a while. Not a fault: a long think
        /// or a silent build looks the same.
        var isQuiet = false
    }

    /// What a running mark says, in its tooltip and to VoiceOver.
    static func runningLabel(quiet: Bool) -> String {
        quiet ? "Running, no recent updates" : "Running"
    }

    /// "Waiting on 1 command", or nil when none runs.
    static func commandsLabel(_ count: Int) -> String? {
        count > 0 ? "Waiting on \(count) command\(count == 1 ? "" : "s")" : nil
    }

    /// Activity implied purely by `session.json`'s `status` plus whether an active process holds it.
    /// When a live host entry exists, `isHostWorking` is authoritative (an idle host holds `.lock`
    /// itself, so `isLockHeld` applies only to unhosted plain CLI sessions).
    static func diskActivity(
        status: String,
        isHostWorking: Bool,
        isLockHeld: Bool
    ) -> SessionPane.Activity {
        switch status {
        case "failed", "interrupted":
            return .failed
        case "running":
            return (isHostWorking || isLockHeld) ? .running : .failed
        default:
            return .idle
        }
    }

    /// Stable token identifying a session's current failure state for Clear/Restore Error persistence.
    static func failureToken(turns: Int, status: String) -> String {
        "\(turns):\(status)"
    }

    /// Human-readable reason for a persisted or host failure status.
    static func failureReason(for status: String) -> String {
        switch status {
        case "running": return "Session ended mid-turn"
        case "interrupted": return "Turn was interrupted"
        default: return "Last turn failed"
        }
    }

    /// Combine live pane/host state with on-disk `session.json` state, error acknowledgment,
    /// and any persisted `notify_user` attention flag.
    static func resolve(
        paneActivity: SessionPane.Activity? = nil,
        paneFailureReason: String? = nil,
        host: HostStatus? = nil,
        info: SessionInfo? = nil,
        isLockHeld: Bool = false,
        acknowledgedToken: String? = nil,
        paneErrorDismissed: Bool = false,
        attention: SessionAttention? = nil
    ) -> Resolution {
        var resolution = resolveActivity(
            paneActivity: paneActivity,
            paneFailureReason: paneFailureReason,
            host: host,
            info: info,
            isLockHeld: isLockHeld,
            acknowledgedToken: acknowledgedToken,
            paneErrorDismissed: paneErrorDismissed,
            hasAttention: attention != nil)
        if resolution.activity == .waiting {
            resolution.attention = attention
            resolution.waitsOnFlagOnly = attention != nil && paneActivity != .waiting && host?.waitingForUser != true
        }
        if resolution.activity == .idle { resolution.runningCommands = host?.runningCommands ?? 0 }
        if resolution.activity == .running, let host, host.isWorking {
            resolution.isQuiet = host.quietSince != nil
        }
        return resolution
    }

    private static func resolveActivity(
        paneActivity: SessionPane.Activity?,
        paneFailureReason: String?,
        host: HostStatus?,
        info: SessionInfo?,
        isLockHeld: Bool,
        acknowledgedToken: String?,
        paneErrorDismissed: Bool,
        hasAttention: Bool
    ) -> Resolution {
        if paneActivity == .waiting || host?.waitingForUser == true {
            return Resolution(
                activity: .waiting, hasUnderlyingFailure: false,
                isFailureAcknowledged: false, failureReason: nil)
        }
        if paneActivity == .running || host?.isWorking == true {
            return Resolution(
                activity: .running, hasUnderlyingFailure: false,
                isFailureAcknowledged: false, failureReason: nil)
        }
        // Live pane connection or startup failure (host crashed/failed to boot/agent failed).
        if let paneFailureReason, !paneFailureReason.isEmpty {
            return Resolution(
                activity: paneErrorDismissed ? (hasAttention ? .waiting : .idle) : .failed,
                hasUnderlyingFailure: true,
                isFailureAcknowledged: paneErrorDismissed,
                failureReason: paneFailureReason)
        }
        // Live host finished a turn with a failed/interrupted outcome.
        if let host, host.isFailedOutcome {
            let token = failureToken(turns: info?.turns ?? 0, status: host.outcome)
            let ack = acknowledgedToken == token
            return Resolution(
                activity: ack ? (hasAttention ? .waiting : .idle) : .failed,
                hasUnderlyingFailure: true,
                isFailureAcknowledged: ack,
                failureReason: failureReason(for: host.outcome))
        }
        // Live host explicitly finished calmly ("done" or "cancelled"): authoritative even before history reloads.
        if let host, host.outcome == "done" || host.outcome == "cancelled" {
            if hasAttention {
                return Resolution(
                    activity: .waiting, hasUnderlyingFailure: false,
                    isFailureAcknowledged: false, failureReason: nil)
            }
            return Resolution(
                activity: .idle, hasUnderlyingFailure: false,
                isFailureAcknowledged: false, failureReason: nil)
        }
        // Disk state: applies to dormant/recent rows and hosts that haven't run a turn yet (`outcome == ""`).
        if let info {
            // When a live host exists, `host.isWorking` (checked above) is authoritative —
            // an idle host holds `.lock` itself, so `isLockHeld` only signals an active plain CLI session.
            let disk = diskActivity(
                status: info.status,
                isHostWorking: host?.isWorking == true,
                isLockHeld: host == nil && isLockHeld)
            if disk == .running {
                return Resolution(
                    activity: .running, hasUnderlyingFailure: false,
                    isFailureAcknowledged: false, failureReason: nil)
            }
            if disk == .failed {
                let token = failureToken(turns: info.turns, status: info.status)
                let ack = acknowledgedToken == token
                return Resolution(
                    activity: ack ? (hasAttention ? .waiting : .idle) : .failed,
                    hasUnderlyingFailure: true,
                    isFailureAcknowledged: ack,
                    failureReason: failureReason(for: info.status))
            }
        }
        // Unhosted terminal pane with an OSC error report.
        if paneActivity == .failed {
            return Resolution(
                activity: paneErrorDismissed ? (hasAttention ? .waiting : .idle) : .failed,
                hasUnderlyingFailure: true,
                isFailureAcknowledged: paneErrorDismissed,
                failureReason: "Last turn failed")
        }
        if hasAttention {
            return Resolution(
                activity: .waiting, hasUnderlyingFailure: false,
                isFailureAcknowledged: false, failureReason: nil)
        }
        return Resolution(
            activity: .idle, hasUnderlyingFailure: false,
            isFailureAcknowledged: false, failureReason: nil)
    }

    /// The token to persist when the user acknowledges an error for a session.
    static func currentFailureToken(host: HostStatus?, info: SessionInfo?) -> String? {
        if let host, host.isFailedOutcome {
            return failureToken(turns: info?.turns ?? 0, status: host.outcome)
        }
        if let info,
           info.status == "failed" || info.status == "interrupted" || info.status == "running" {
            return failureToken(turns: info.turns, status: info.status)
        }
        return nil
    }

    /// Seed failure acknowledgments on first launch across both `listed` and `archived`
    /// historical sessions so pre-existing failures (including sessions later unarchived)
    /// follow one consistent rule and do not suddenly light up in Needs You.
    ///
    /// Active sessions (held by a working host, or a plain CLI lock when no host is known)
    /// are skipped so in-flight turns are never pre-acknowledged.
    static func seedAcknowledgedFailures(
        listed: [SessionInfo],
        archived: [SessionInfo],
        hosted: Set<String> = [],
        hostStatuses: [String: HostStatus] = [:],
        lockedRunning: Set<String> = [],
        existing: [String: String] = [:]
    ) -> [String: String] {
        var seeded = existing
        for info in listed + archived {
            let host = hostStatuses[info.id]
            let isHostWorking: Bool
            let isLockHeld: Bool
            if let host {
                isHostWorking = host.isWorking
                isLockHeld = false
            } else if hosted.contains(info.id) {
                // Live host exists on disk before `HostWatcher` has reported its state;
                // avoid pre-acknowledging a potentially active session.
                isHostWorking = true
                isLockHeld = false
            } else {
                isHostWorking = false
                isLockHeld = lockedRunning.contains(info.id)
            }
            if isHostWorking { continue }
            let disk = diskActivity(
                status: info.status,
                isHostWorking: isHostWorking,
                isLockHeld: isLockHeld)
            if disk == .failed {
                seeded[info.id] = failureToken(turns: info.turns, status: info.status)
            }
        }
        return seeded
    }

    struct FailureSeedState: Equatable {
        var failuresSeeded: Bool
        var archivedFailuresSeeded: Bool
        var acknowledged: [String: String]
    }

    /// Apply one-time failure seeding separately for listed and archived sessions so upgrades
    /// from builds that only seeded listed sessions still seed pre-existing archived failures
    /// once without re-seeding newly failed listed sessions.
    static func applyFailureSeeding(
        listed: [SessionInfo],
        archived: [SessionInfo],
        hosted: Set<String> = [],
        hostStatuses: [String: HostStatus] = [:],
        lockedRunning: Set<String> = [],
        failuresSeeded: Bool,
        archivedFailuresSeeded: Bool,
        existing: [String: String] = [:]
    ) -> FailureSeedState {
        guard !failuresSeeded || !archivedFailuresSeeded else {
            return FailureSeedState(
                failuresSeeded: true,
                archivedFailuresSeeded: true,
                acknowledged: existing)
        }
        let updated = seedAcknowledgedFailures(
            listed: failuresSeeded ? [] : listed,
            archived: archivedFailuresSeeded ? [] : archived,
            hosted: hosted,
            hostStatuses: hostStatuses,
            lockedRunning: lockedRunning,
            existing: existing)
        return FailureSeedState(
            failuresSeeded: true,
            archivedFailuresSeeded: true,
            acknowledged: updated)
    }
}
