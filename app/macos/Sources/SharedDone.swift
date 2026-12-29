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
    }

    struct Shared: Codable, Equatable {
        let updated: Double
        /// Days without activity before a session counts as done, 0 for never.
        let afterDays: Int
        let sessions: [String: Mark]
        let mobileApplied: Double

        enum CodingKeys: String, CodingKey {
            case updated, sessions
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

    func write(_ marks: [String: DoneMark], afterDays: Int) {
        guard isSharing else { return }
        let shared = Shared(
            updated: Date().timeIntervalSince1970, afterDays: afterDays,
            sessions: marks.mapValues {
                Mark(done: $0.done, turns: $0.turns, at: $0.at.timeIntervalSince1970, automatic: $0.automatic)
            },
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
        history.doneShare?.watch { [weak self] in self?.applyMobileDone() }
    }

    /// Mark done, or put back in To Do, what phones chose (`mobile-done.json`).
    func applyMobileDone() {
        if serviceOwner !== self { return serviceOwner.applyMobileDone() }
        let history = resources.sessionHistory
        guard let share = history.doneShare else { return }
        let pending = share.pending()
        guard !pending.isEmpty else { return }
        share.markApplied(pending)
        var decided: [String: Bool] = [:], needingAction: Set<String> = []
        for choice in pending {
            let id = choice.session
            let disk = SessionInfo.diskReadState(sessionID: id)
            guard disk?.archived != true, let row = row(forSessionID: id) else { continue }
            // A reply that came after the phone's choice is still to do.
            if choice.done, (disk?.turns ?? history.historyByID[id]?.turns ?? 0) > choice.turns { continue }
            if reviewItems[id]?.snapshot.status.needsAction == true { needingAction.insert(id) }
            for workspace in presentations { workspace.peek.clearHover(sessionID: id) }
            settle(choice.done, row: row, id: id)
            decided[id] = choice.done
        }
        history.setDone(decided, needingAction: needingAction)
    }

    private func row(forSessionID id: String) -> SidebarRow? {
        if let pane = panes.first(where: { $0.sessionID == id }) { return .pane(pane) }
        return resources.sessionHistory.historyByID[id].map(SidebarRow.recent)
    }
}
