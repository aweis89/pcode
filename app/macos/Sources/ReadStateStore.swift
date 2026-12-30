import Combine
import Foundation

/// Watches an atomically-replaced JSON file written by `pcode mobile` via its parent directory's
/// kqueue descriptor, dispatching `onChange` on the main queue only when `(inode, mtime, size)` changes.
final class MobileFileWatcher {
    private struct FileStamp: Equatable {
        let inode: UInt64
        let sec: Int
        let nsec: Int
        let size: Int64
    }

    private let fileURL: URL
    private let queue: DispatchQueue
    private var source: DispatchSourceFileSystemObject?
    private var checkPending = false
    private var lastStamp: FileStamp?
    private var onChange: (() -> Void)?

    init(fileURL: URL, label: String) {
        self.fileURL = fileURL
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    deinit {
        source?.cancel()
    }

    func start(onChange: @escaping () -> Void) {
        let first = self.onChange == nil
        self.onChange = onChange
        guard first else { return }
        queue.async { [weak self] in
            // Open the kqueue source before checking the current stamp so no write between
            // initial apply and watcher setup can be missed.
            self?.openSourceIfNeeded()
            self?.checkChanged()
        }
    }

    func poll() {
        guard onChange != nil else { return }
        queue.async { [weak self] in
            self?.openSourceIfNeeded()
            self?.checkChanged()
        }
    }

    private func openSourceIfNeeded() {
        guard source == nil else { return }
        let dir = fileURL.deletingLastPathComponent()
        let fd = Darwin.open(dir.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let flags = source?.data, !flags.isDisjoint(with: [.delete, .rename]) {
                source?.cancel()
                self.source = nil
            }
            self.scheduleCheck()
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.source = source
    }

    private func scheduleCheck() {
        guard !checkPending else { return }
        checkPending = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.checkPending = false
            self.openSourceIfNeeded()
            self.checkChanged()
        }
    }

    private func checkChanged() {
        let stamp = Self.fileStamp(fileURL)
        guard stamp != lastStamp else { return }
        lastStamp = stamp
        guard stamp != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }
    }

    private static func fileStamp(_ url: URL) -> FileStamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileStamp(
            inode: info.st_ino,
            sec: info.st_mtimespec.tv_sec,
            nsec: info.st_mtimespec.tv_nsec,
            size: Int64(info.st_size))
    }
}

/// What the user has read, and which failures they cleared, shared by every window. What a
/// window is looking at right now, and for how long, stays with that window.
final class ReadStateStore: ObservableObject {
    private static let unseenKey = "PCodeWorkspaceUnseenSessions"
    private static let lastSeenKey = "PCodeWorkspaceLastSeenPositions"
    private static let lastSeenTurnsKey = "PCodeWorkspaceLastSeenTurns"
    private static let lastSeenTurnsSeededKey = "PCodeWorkspaceLastSeenTurnsSeeded"
    private static let stoppedUnseenAbsorbedKey = "PCodeWorkspaceStoppedUnseenAbsorbed"
    private static let hostUnseenDismissedKey = "PCodeWorkspaceHostUnseenDismissed"
    private static let mobileUnreadAppliedKey = "PCodeWorkspaceMobileUnreadApplied"
    private static let acknowledgedFailuresKey = "PCodeWorkspaceAcknowledgedFailures"
    private static let dismissedWarningsKey = "PCodeWorkspaceDismissedWarnings"
    private static let failuresSeededKey = "PCodeWorkspaceFailuresSeeded"
    private static let archivedFailuresSeededKey = "PCodeWorkspaceArchivedFailuresSeeded"

    private let defaults: UserDefaults
    /// Where `pcode mobile` reads what is unread here, for the phone's list.
    private let sharedUnread: URL?

    /// Reading a session settles its finished and failed alerts: called with its ID, before
    /// `unseenChanged`.
    var sessionRead: (String) -> Void = { _ in }
    /// The same for all of them at once.
    var sessionsRead: (Set<String>) -> Void = { _ in }
    /// `unseenIDs` changed, and is saved.
    var unseenChanged: () -> Void = {}
    /// `acknowledgedFailures` changed, and is saved.
    var acknowledgedFailuresChanged: () -> Void = {}

    /// Sessions whose latest response hasn't been looked at in this app.
    @Published private(set) var unseenIDs: Set<String> {
        didSet {
            if unseenIDs != oldValue {
                let read = oldValue.subtracting(unseenIDs)
                for id in read { sessionRead(id) }
                if !read.isEmpty { sessionsRead(read) }
                defaults.set(Array(unseenIDs), forKey: Self.unseenKey)
                shareUnseen()
                unseenChanged()
            }
        }
    }

    /// Failures explicitly cleared by the user (or seeded on first migration), keyed by
    /// session ID -> `SidebarStatus.failureToken(turns:status:)`.
    @Published private(set) var acknowledgedFailures: [String: String] {
        didSet {
            if acknowledgedFailures != oldValue {
                defaults.set(acknowledgedFailures, forKey: Self.acknowledgedFailuresKey)
                acknowledgedFailuresChanged()
            }
        }
    }
    /// Work warnings the user dismissed, keyed by session ID -> `WorkSnapshot.warningToken`.
    @Published private(set) var dismissedWarnings: [String: String] {
        didSet {
            if dismissedWarnings != oldValue { defaults.set(dismissedWarnings, forKey: Self.dismissedWarningsKey) }
        }
    }
    private var failuresSeeded: Bool {
        didSet {
            if failuresSeeded != oldValue {
                defaults.set(failuresSeeded, forKey: Self.failuresSeededKey)
            }
        }
    }
    private var archivedFailuresSeeded: Bool {
        didSet {
            if archivedFailuresSeeded != oldValue {
                defaults.set(archivedFailuresSeeded, forKey: Self.archivedFailuresSeededKey)
            }
        }
    }

    /// Per session, the highest completed turn count (`session.json.turns`) the user has seen.
    /// Drives unread detection across restarts and host idle-stops.
    private(set) var lastSeenTurns: [String: Int] {
        didSet {
            if lastSeenTurns != oldValue {
                defaults.set(lastSeenTurns, forKey: Self.lastSeenTurnsKey)
            }
        }
    }
    private var lastSeenTurnsSeeded: Bool {
        didSet {
            if lastSeenTurnsSeeded != oldValue {
                defaults.set(lastSeenTurnsSeeded, forKey: Self.lastSeenTurnsSeededKey)
            }
        }
    }
    /// `hosts/stopped/<session_id>.json` timestamps already absorbed into `unseenIDs`,
    /// so marking read doesn't re-trigger unread while the stopped file remains for CLI `/attach`.
    private var stoppedUnseenAbsorbed: [String: Double] {
        didSet {
            if stoppedUnseenAbsorbed != oldValue {
                defaults.set(stoppedUnseenAbsorbed, forKey: Self.stoppedUnseenAbsorbedKey)
            }
        }
    }
    /// Per session, how much of its transcript the user had seen when they last left
    /// it read (`UnreadBoundary.Position`, encoded), for where the transcript opens when unread.
    private var lastSeenPositions: [String: String] {
        didSet {
            if lastSeenPositions != oldValue {
                defaults.set(lastSeenPositions, forKey: Self.lastSeenKey)
            }
        }
    }
    /// Hosts whose `unseen` flag the user answered with Mark as Read, keyed by
    /// `sessionID -> "<hostID>:<turns>"`: the flag stays up until someone attaches, so
    /// persist dismissals across app restarts and host idle-stops without colliding across hosts.
    private var hostUnseenDismissed: [String: String] {
        didSet {
            if hostUnseenDismissed != oldValue {
                defaults.set(hostUnseenDismissed, forKey: Self.hostUnseenDismissedKey)
            }
        }
    }
    /// Highest `updated` timestamp from `mobile-unread.json` already applied here.
    private(set) var mobileApplied: Double {
        didSet {
            if mobileApplied != oldValue {
                defaults.set(mobileApplied, forKey: Self.mobileUnreadAppliedKey)
            }
        }
    }

    init(defaults: UserDefaults = .standard, sharedUnread: URL? = nil) {
        self.defaults = defaults
        self.sharedUnread = sharedUnread
        func saved<Value>(_ key: String) -> [String: Value] { defaults.dictionary(forKey: key) as? [String: Value] ?? [:] }
        unseenIDs = Set(defaults.stringArray(forKey: Self.unseenKey) ?? [])
        acknowledgedFailures = saved(Self.acknowledgedFailuresKey)
        dismissedWarnings = saved(Self.dismissedWarningsKey)
        failuresSeeded = defaults.bool(forKey: Self.failuresSeededKey)
        archivedFailuresSeeded = defaults.bool(forKey: Self.archivedFailuresSeededKey)
        lastSeenTurns = saved(Self.lastSeenTurnsKey)
        lastSeenTurnsSeeded = defaults.bool(forKey: Self.lastSeenTurnsSeededKey)
        stoppedUnseenAbsorbed = saved(Self.stoppedUnseenAbsorbedKey)
        lastSeenPositions = saved(Self.lastSeenKey)
        hostUnseenDismissed = saved(Self.hostUnseenDismissedKey)
        mobileApplied = defaults.double(forKey: Self.mobileUnreadAppliedKey)
        mobileWatcher = sharedUnread.map {
            MobileFileWatcher(
                fileURL: $0.deletingLastPathComponent().appendingPathComponent("mobile-unread.json"),
                label: "com.pcode.mobile-unread-watch")
        }
    }

    // MARK: Sharing with the phone

    /// `src/pcode/mobile_sessions.py` reads it. A response that finished after `updated` may
    /// not have been noticed here yet, so there the host's own flag still counts.
    /// `mobileApplied` tells `pcode mobile` which phone read/unread changes are already folded in.
    struct SharedUnread: Codable, Equatable {
        let updated: Double
        let sessions: [String]
        var mobileApplied: Double?

        enum CodingKeys: String, CodingKey {
            case updated, sessions
            case mobileApplied = "mobile_applied"
        }

        static func read(_ url: URL) -> Self? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        }
    }

    /// Written by `pcode mobile` (`src/pcode/mobile_sessions.py`) when a phone marks a
    /// session read or unread.
    struct MobileUnread: Codable, Equatable {
        struct Entry: Codable, Equatable {
            let unread: Bool
            let updated: Double
            let turns: Int
        }

        let sessions: [String: Entry]

        static func read(_ url: URL) -> Self? {
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawSessions = root["sessions"] as? [String: Any]
            else { return nil }
            var decoded: [String: Entry] = [:]
            for (id, value) in rawSessions {
                guard let dict = value as? [String: Any],
                      let unread = dict["unread"] as? Bool,
                      let updated = (dict["updated"] as? NSNumber)?.doubleValue
                else { continue }
                let turns = (dict["turns"] as? NSNumber)?.intValue ?? 0
                decoded[id] = Entry(unread: unread, updated: updated, turns: turns)
            }
            return Self(sessions: decoded)
        }
    }

    /// Nil in tests and in any other build of the app, whose read state is its own.
    static func sharedUnreadURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard environment["XCTestConfigurationFilePath"] == nil,
              AppIdentity.sanitizedBundleSuffix(bundleIdentifier) == nil else { return nil }
        return SessionInfo.root.deletingLastPathComponent().appendingPathComponent("app-unread.json")
    }

    var mobileUnreadURL: URL? {
        sharedUnread?.deletingLastPathComponent().appendingPathComponent("mobile-unread.json")
    }

    /// Whether what finished while the app was closed was looked at (`reconcileTurnCounts`).
    private(set) var hasReconciled = false
    private var isSharing = false
    private var batchingShare = false
    private var sharePending = false
    private let mobileWatcher: MobileFileWatcher?

    /// Share from now on: call once the hosts and the history were both taken in. Sharing
    /// earlier would pass off what finished while the app was closed as read.
    func startSharing() {
        guard !isSharing, let sharedUnread else { return }
        isSharing = true
        let existing = SharedUnread.read(sharedUnread)
        // Left alone when it says the same: its time is when something was last read here.
        if existing.map({ Set($0.sessions) }) != unseenIDs
            || (existing?.mobileApplied ?? 0) < mobileApplied {
            shareUnseen()
        }
    }

    /// Phone read/unread changes newer than `mobileApplied`, oldest first.
    func pendingMobileMarks() -> [(id: String, entry: MobileUnread.Entry)] {
        guard let url = mobileUnreadURL, let saved = MobileUnread.read(url) else { return [] }
        return saved.sessions
            .filter { $0.value.updated > mobileApplied }
            .sorted { $0.value.updated < $1.value.updated }
            .map { (id: $0.key, entry: $0.value) }
    }

    /// Whether a phone's mark should still be applied given current turn counts and hosts.
    /// A read mark is skipped if a newer turn or unseen response arrived after the phone read it.
    /// An unread mark is skipped if a later turn was already read on this Mac.
    static func shouldApplyMobileMark(
        _ mark: MobileUnread.Entry,
        diskTurns: Int?,
        savedTurns: Int?,
        liveHost: HostStatus?,
        stoppedEntry: HostStatus.StoppedUnseenEntry?,
        lastSeenTurns: Int? = nil
    ) -> Bool {
        if mark.unread {
            if let seen = lastSeenTurns, seen > mark.turns { return false }
            return true
        }
        // Prefer fresh disk turns over cached history turns (and never mix per-host turns here).
        let currentTurns = diskTurns ?? savedTurns ?? 0
        if currentTurns > mark.turns { return false }
        if let host = liveHost, host.unseen, host.updated > mark.updated { return false }
        if let stopped = stoppedEntry, stopped.updated > mark.updated { return false }
        return true
    }

    /// Batch a set of phone changes into one `app-unread.json` write that also advances `mobileApplied`.
    func batchMobileApply(_ maxUpdated: Double, apply: () -> Void) {
        let wasBatching = batchingShare
        batchingShare = true
        defer {
            batchingShare = wasBatching
            if !wasBatching {
                let advanced = maxUpdated > mobileApplied
                if advanced { mobileApplied = maxUpdated }
                if sharePending || advanced {
                    sharePending = false
                    shareUnseen()
                }
            }
        }
        apply()
    }

    /// Watch `mobile-unread.json` for changes made while the app is open.
    func startWatchingMobileUnread(onChange: @escaping () -> Void) {
        mobileWatcher?.start(onChange: onChange)
    }

    /// Reopen the watcher if needed and notify on main when `mobile-unread.json` changed.
    func pollMobileUnread() {
        mobileWatcher?.poll()
    }

    private func shareUnseen() {
        guard isSharing, let sharedUnread else { return }
        if batchingShare {
            sharePending = true
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: sharedUnread.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(SharedUnread(
                updated: Date().timeIntervalSince1970,
                sessions: unseenIDs.sorted(),
                mobileApplied: mobileApplied > 0 ? mobileApplied : nil
            )).write(to: sharedUnread, options: .atomic)
        } catch {
            NSLog("pcode: could not share unread sessions: %@", error.localizedDescription)
        }
    }

    // MARK: Unread responses

    /// Mark a session unread. Publishes even when it already was, as an explicit action or a
    /// history reload does.
    func markUnread(_ id: String) {
        hostUnseenDismissed[id] = nil
        unseenIDs.insert(id)
    }

    /// The same for a response an open pane reports, publishing only what is new.
    func responseUnseen(_ id: String) {
        hostUnseenDismissed[id] = nil
        if !unseenIDs.contains(id) { unseenIDs.insert(id) }
    }

    /// Persist an unseen response a background host reports.
    func absorbUnseen(_ id: String, from host: HostStatus) {
        if hostReportsUnseen(host), !unseenIDs.contains(id) { unseenIDs.insert(id) }
    }

    /// Drop a session's unread mark without recording what was seen: it was archived or
    /// deleted, or its response belongs to another session now.
    func forgetUnread(_ id: String) {
        unseenIDs.remove(id)
    }

    /// Mark a session read, against its live host or else the one that idle-stopped.
    func markRead(_ id: String, savedTurns: Int?, liveHost: HostStatus?, rowTurns: Int = 0) {
        let stoppedEntry = liveHost == nil ? HostStatus.stoppedUnseenEntry(forSessionID: id) : nil
        Unread.applyMarkRead(
            sessionID: id,
            diskTurns: SessionInfo.diskTurnCount(sessionID: id),
            savedTurns: savedTurns,
            liveHost: liveHost,
            stoppedEntry: stoppedEntry,
            rowTurns: rowTurns,
            unseenIDs: &unseenIDs,
            lastSeenTurns: &lastSeenTurns,
            dismissedHostTokens: &hostUnseenDismissed,
            stoppedAbsorbed: &stoppedUnseenAbsorbed
        )
    }

    /// Whether a host's `unseen` flag still stands (not answered with Mark as Read).
    func hostReportsUnseen(_ host: HostStatus) -> Bool {
        Unread.hostReportsUnseen(host, dismissedHostTokens: hostUnseenDismissed)
    }

    func pruneDismissedHosts(liveStatuses: [String: HostStatus]) {
        hostUnseenDismissed = Unread.pruneDismissedHosts(hostUnseenDismissed, liveStatuses: liveStatuses)
    }

    /// Start counting unread turns from `turns`, unless the session already has a baseline.
    func startCounting(_ id: String, from turns: Int) {
        if lastSeenTurns[id] == nil { lastSeenTurns[id] = turns }
    }

    func lastSeenPosition(_ id: String) -> UnreadBoundary.Position? {
        lastSeenPositions[id].flatMap(UnreadBoundary.Position.init(encoded:))
    }

    func recordLastSeen(_ position: UnreadBoundary.Position, for id: String) {
        lastSeenPositions[id] = position.encoded
    }

    // MARK: Acknowledged failures

    func acknowledgeFailure(_ id: String, token: String) {
        acknowledgedFailures[id] = token
    }

    /// Publishes even when there is nothing to clear.
    func clearAcknowledgedFailure(_ id: String) {
        acknowledgedFailures.removeValue(forKey: id)
    }

    // MARK: Dismissed work warnings

    func dismissWarning(_ id: String, token: String) {
        dismissedWarnings[id] = token
    }

    /// A new turn may leave the same problem behind, which is worth saying again.
    func restoreWarning(_ id: String) {
        if dismissedWarnings[id] != nil { dismissedWarnings[id] = nil }
    }

    // MARK: History reload

    /// Every session with saved read state, so a reload can check that it still exists.
    var trackedSessionIDs: Set<String> {
        unseenIDs
            .union(acknowledgedFailures.keys)
            .union(dismissedWarnings.keys)
            .union(lastSeenTurns.keys)
            .union(stoppedUnseenAbsorbed.keys)
            .union(hostUnseenDismissed.keys)
    }

    /// Forget sessions deleted outside the app.
    func prune(gone: Set<String>) {
        // Only assign what loses an entry: a no-op write to a published property still publishes.
        if let kept = Unread.pruning(unseenIDs, gone: gone) { unseenIDs = kept }
        if let kept = Unread.pruning(lastSeenPositions, gone: gone) { lastSeenPositions = kept }
        if let kept = Unread.pruning(lastSeenTurns, gone: gone) { lastSeenTurns = kept }
        if let kept = Unread.pruning(stoppedUnseenAbsorbed, gone: gone) { stoppedUnseenAbsorbed = kept }
        if let kept = Unread.pruning(hostUnseenDismissed, gone: gone) { hostUnseenDismissed = kept }
        if let kept = Unread.pruning(acknowledgedFailures, gone: gone) { acknowledgedFailures = kept }
        if let kept = Unread.pruning(dismissedWarnings, gone: gone) { dismissedWarnings = kept }
    }

    /// First launch with disk-derived failure indicators (and one-time upgrade for
    /// pre-existing installs that seeded listed sessions before archived ones):
    /// acknowledge pre-existing old failures so historical sessions don't flood
    /// the sidebar red or light up inconsistently on unarchive.
    func seedFailures(
        listed: [SessionInfo], archived: [SessionInfo], hosted: Set<String>,
        hostStatuses: [String: HostStatus], lockedRunning: Set<String>
    ) {
        guard !failuresSeeded || !archivedFailuresSeeded else { return }
        let seeded = SidebarStatus.applyFailureSeeding(
            listed: listed,
            archived: archived,
            hosted: hosted,
            hostStatuses: hostStatuses,
            lockedRunning: lockedRunning,
            failuresSeeded: failuresSeeded,
            archivedFailuresSeeded: archivedFailuresSeeded,
            existing: acknowledgedFailures)
        if seeded.acknowledged != acknowledgedFailures {
            acknowledgedFailures = seeded.acknowledged
        }
        failuresSeeded = seeded.failuresSeeded
        archivedFailuresSeeded = seeded.archivedFailuresSeeded
    }

    /// Reconcile unread state from persisted turn counts and remembered stopped hosts. Returns
    /// the sessions to mark unread, for the caller: an open pane carries its own flag too.
    func reconcileTurnCounts(
        sessions: [SessionInfo], viewedSessionID: String?,
        stoppedEntries: [String: HostStatus.StoppedUnseenEntry]
    ) -> Set<String> {
        let reconciled = Unread.reconcileTurnCounts(
            sessions: sessions.map { ($0.id, $0.turns) },
            lastSeenTurns: lastSeenTurns,
            seeded: lastSeenTurnsSeeded,
            currentUnseen: unseenIDs,
            viewedSessionID: viewedSessionID,
            stoppedUnseen: stoppedEntries.mapValues(\.updated),
            stoppedAbsorbed: stoppedUnseenAbsorbed,
            stoppedUnseenTokens: stoppedEntries.compactMapValues(\.hostUnseenToken),
            dismissedHostTokens: hostUnseenDismissed)
        lastSeenTurns = reconciled.lastSeenTurns
        stoppedUnseenAbsorbed = reconciled.stoppedAbsorbed
        hostUnseenDismissed = reconciled.dismissedHostTokens
        if !lastSeenTurnsSeeded { lastSeenTurnsSeeded = true }
        hasReconciled = true
        return reconciled.newlyUnseen
    }
}

extension Workspace {
    /// Fold read/unread changes recorded by `pcode mobile` (`mobile-unread.json`) into the Mac app.
    func applyMobileUnread() {
        if serviceOwner !== self { return serviceOwner.applyMobileUnread() }
        let readState = resources.readState
        let pending = readState.pendingMobileMarks()
        guard !pending.isEmpty else { return }
        let maxUpdated = pending.map(\.entry.updated).max() ?? readState.mobileApplied
        readState.batchMobileApply(maxUpdated) {
            for (id, mark) in pending {
                let diskState = SessionInfo.diskReadState(sessionID: id)
                if diskState?.archived
                    ?? resources.sessionHistory.archivedHistory.contains(where: { $0.id == id }) {
                    continue
                }
                let pane = panes.first(where: { $0.sessionID == id })
                let liveHost = HostStatus.liveStatus(forSessionID: id)
                let savedTurns = resources.sessionHistory.historyByID[id]?.turns
                // Skip sessions deleted on disk so ghost IDs don't enter unseenIDs/lastSeenTurns.
                guard diskState != nil || pane != nil || liveHost != nil || savedTurns != nil else { continue }
                let stoppedEntry = liveHost == nil ? HostStatus.stoppedUnseenEntry(forSessionID: id) : nil
                guard ReadStateStore.shouldApplyMobileMark(
                    mark,
                    diskTurns: diskState?.turns,
                    savedTurns: savedTurns,
                    liveHost: liveHost,
                    stoppedEntry: stoppedEntry,
                    lastSeenTurns: readState.lastSeenTurns[id]
                ) else { continue }
                if let pane {
                    presentation(for: pane).setUnread(mark.unread, row: .pane(pane))
                } else {
                    let rowKey = Unread.key(sessionID: id, paneID: nil)
                    for workspace in presentations {
                        workspace.peek.clearHover(sessionID: id)
                        workspace.sidebarList.releasePosition(of: rowKey)
                    }
                    if mark.unread {
                        readState.markUnread(id)
                    } else {
                        MainActor.assumeIsolated { resources.attention.notificationWatcher.acknowledge(sessionID: id) }
                        readState.markRead(id, savedTurns: savedTurns, liveHost: liveHost, rowTurns: mark.turns)
                        for workspace in presentations {
                            workspace.sidebarList.pruneExpandedActiveForkParents()
                        }
                    }
                }
            }
        }
    }
}
