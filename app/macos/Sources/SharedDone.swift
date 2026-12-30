import Combine
import Foundation

/// Which sessions are done, kept the same here and on phones: `app-done.json` says what this app
/// has, and `mobile-done.json` what phones chose since. `src/pcode/mobile_sessions.py` reads
/// one and writes the other.
final class DoneShare {
    struct Mark: Codable, Equatable {
        let done: Bool
        let turns: Int
        let at: Double
        let automatic: Bool
        /// Whether its work already needed the user then (`DoneMark.needsAction`).
        let needsAction: Bool?

        enum CodingKeys: String, CodingKey {
            case done, turns, at, automatic
            case needsAction = "needs_action"
        }
    }

    struct Shared: Codable, Equatable {
        let updated: Double
        /// Days without activity before a session counts as done, 0 for never.
        let afterDays: Int
        let sessions: [String: Mark]
        /// Sessions whose work needs the user now.
        let needingAction: [String]
        /// Why the work of a session isn't finished (`SidebarRowFacts.boardWork`).
        let openWork: [String: String]
        /// Sessions whose pull request GitHub says is merged.
        let mergedWork: [String]
        let mobileApplied: Double

        enum CodingKeys: String, CodingKey {
            case updated, sessions
            case needingAction = "needing_action"
            case openWork = "open_work"
            case mergedWork = "merged_work"
            case afterDays = "after_days"
            case mobileApplied = "mobile_applied"
        }
    }

    /// A phone's choice, and the turn count it was made at.
    struct Choice: Equatable {
        let session: String
        let done: Bool
        let updated: Double
        let turns: Int
    }

    private static let appliedKey = "PCodeWorkspaceMobileDoneApplied"

    private let defaults: UserDefaults
    private let file: URL
    private let mobileFile: URL
    private let watcher: MobileFileWatcher
    private var isSharing = false
    private var needingAction: Set<String> = []
    private var openWork: [String: String] = [:]
    private var mergedWork: Set<String> = []
    fileprivate var warnings: AnyCancellable?
    /// Highest `updated` of the phone choices already applied here.
    private(set) var applied: Double {
        didSet { defaults.set(applied, forKey: Self.appliedKey) }
    }

    init(folder: URL, defaults: UserDefaults) {
        self.defaults = defaults
        file = folder.appendingPathComponent("app-done.json")
        mobileFile = folder.appendingPathComponent("mobile-done.json")
        watcher = MobileFileWatcher(fileURL: mobileFile, label: "com.pcode.mobile-done-watch")
        applied = defaults.double(forKey: Self.appliedKey)
    }

    /// Phone choices not applied yet, oldest first.
    func pending() -> [Choice] {
        guard let data = try? Data(contentsOf: mobileFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = root["sessions"] as? [String: Any] else { return [] }
        return sessions.compactMap { id, value in
            guard let item = value as? [String: Any], let done = item["done"] as? Bool,
                  let updated = (item["updated"] as? NSNumber)?.doubleValue, updated > applied,
                  let turns = (item["turns"] as? NSNumber)?.intValue else { return nil }
            return Choice(session: id, done: done, updated: updated, turns: turns)
        }
        .sorted { ($0.updated, $0.session) < ($1.updated, $1.session) }
    }

    /// Call before what they change is saved, so the file never has one without the other.
    func markApplied(_ choices: [Choice]) {
        applied = max(applied, choices.map(\.updated).max() ?? 0)
    }

    func start(_ marks: [String: DoneMark], afterDays: Int) {
        guard !isSharing else { return }
        isSharing = true
        write(marks, afterDays: afterDays)
    }

    func setWork(
        needingAction ids: Set<String>, open: [String: String], merged: Set<String>,
        marks: [String: DoneMark], afterDays: Int
    ) {
        guard ids != needingAction || open != openWork || merged != mergedWork else { return }
        (needingAction, openWork, mergedWork) = (ids, open, merged)
        write(marks, afterDays: afterDays)
    }

    func write(_ marks: [String: DoneMark], afterDays: Int) {
        guard isSharing else { return }
        let shared = Shared(
            updated: Date().timeIntervalSince1970, afterDays: afterDays,
            sessions: marks.mapValues {
                Mark(
                    done: $0.done, turns: $0.turns, at: $0.at.timeIntervalSince1970, automatic: $0.automatic,
                    needsAction: $0.needsAction)
            },
            needingAction: needingAction.sorted(),
            openWork: openWork,
            mergedWork: mergedWork.sorted(),
            mobileApplied: applied)
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(shared).write(to: file, options: .atomic)
        } catch {
            NSLog("pcode: could not share done sessions: %@", error.localizedDescription)
        }
    }

    func watch(_ onChange: @escaping () -> Void) { watcher.start(onChange: onChange) }
    func poll() { watcher.poll() }
}

extension Workspace {
    func shareDoneOnceLoaded() {
        let history = resources.sessionHistory
        applyMobileDone()
        history.startSharingDone()
        shareWorkNeedingAction()
        history.doneShare?.warnings = resources.readState.$dismissedWarnings
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.shareWorkNeedingAction() }
        history.doneShare?.watch { [weak self] in self?.applyMobileDone() }
    }

    /// Note, also for phones, which sessions have work that needs the user or isn't finished:
    /// that keeps them out of Done.
    func shareWorkNeedingAction() {
        let history = resources.sessionHistory
        let facts = rowFacts
        var open = Dictionary(uniqueKeysWithValues: reviewItems.keys.compactMap { id in facts.boardWork(id).map { (id, $0) } })
        // What was known before launch holds until its project has been checked.
        for (id, reason) in history.boardWork where reviewItems[id] == nil {
            guard let project = history.historyByID[id]?.normalizedProjectPath ?? (history.hasLoaded ? nil : ""),
                  workMonitor.policies[project] == nil else { continue }
            open[id] = reason
        }
        history.boardWork = open
        history.doneShare?.setWork(
            needingAction: Set(reviewItems.keys.filter(facts.workNeedsAction)), open: open,
            merged: Set(reviewItems.keys.filter(facts.isMergedOnGitHub)),
            marks: history.doneMarks, afterDays: history.doneAfterDays)
    }

    /// Mark done, or put back in To Do, what phones chose (`mobile-done.json`).
    func applyMobileDone() {
        if serviceOwner !== self { return serviceOwner.applyMobileDone() }
        let history = resources.sessionHistory
        guard let share = history.doneShare else { return }
        let pending = share.pending()
        guard !pending.isEmpty else { return }
        share.markApplied(pending)
        var decided: [String: Bool] = [:], dates: [String: Date] = [:]
        var needingAction: Set<String> = [], needsReload = false
        for choice in pending {
            let id = choice.session
            let disk = SessionInfo.diskReadState(sessionID: id)
            let row = row(forSessionID: id)
            guard disk?.archived != true, disk != nil || row != nil else { continue }
            if choice.done {
                // A reply or failure that came after the phone's choice is still to do.
                if (disk?.turns ?? history.historyByID[id]?.turns ?? 0) > choice.turns { continue }
                if let failed = disk?.failed, failed.timeIntervalSince1970 > choice.updated { continue }
                // So is a turn under way, whose question this would dismiss.
                if let row {
                    let now = statusResolution(for: row)
                    guard now.activity == .idle || now.activity == .failed || now.waitsOnFlagOnly else { continue }
                }
            }
            if reviewItems[id]?.snapshot.status.needsAction == true { needingAction.insert(id) }
            for workspace in presentations { workspace.peek.clearHover(sessionID: id) }
            if let row {
                settle(choice.done, row: row, id: id)
            } else {
                // Not loaded yet, such as one from a terminal while the window was hidden.
                needsReload = true
            }
            decided[id] = choice.done
            // Not when they arrive here, together if the app was closed: Done lists the last one first.
            dates[id] = Date(timeIntervalSince1970: choice.updated)
        }
        history.setDone(decided, needingAction: needingAction, dates: dates)
        if needsReload { history.scheduleReload() }
    }

    private func row(forSessionID id: String) -> SidebarRow? {
        if let pane = panes.first(where: { $0.sessionID == id }) { return .pane(pane) }
        return resources.sessionHistory.historyByID[id].map(SidebarRow.recent)
    }
}
