import Foundation

/// What a run was for, read from its ledger row. `resource_jobs` has no command
/// column, so jobs are classified from the purpose the agent gave the job.
enum PCodeActivityKind: String, Equatable, Sendable {
    case install, test, build, job, request

    static func of(_ item: PCodeCoordinationItem) -> Self {
        if item.kind == .request { return .request }
        let words = item.purpose.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        let wordSet = Set(words)
        let firstWord = words.first ?? ""
        let testLead: Set<String> = ["test", "tests", "testing", "verify", "verifying", "check", "checks", "recheck"]
        let installWords: Set<String> = ["install", "installing", "reinstall", "reinstalling"]
        let testWords: Set<String> = [
            "test", "tests", "testing", "verify", "verifying", "check", "checks", "recheck",
            "regression", "regressions", "suite", "suites", "repro", "reproduce", "rerun",
            "repeat", "diagnose", "diagnosing", "confirm", "exercise", "validate", "probe",
            "pytest", "xctest", "isolate",
        ]
        let buildWords: Set<String> = [
            "build", "builds", "building", "compile", "compiling", "render", "rendering", "launch",
        ]
        if !installWords.isDisjoint(with: wordSet), !testLead.contains(firstWord) { return .install }
        if !testWords.isDisjoint(with: wordSet) { return .test }
        if !buildWords.isDisjoint(with: wordSet) { return .build }
        return .job
    }

    var label: String {
        switch self {
        case .install: "Install"
        case .test: "Test run"
        case .build: "Build"
        case .job: "Job"
        case .request: "Request"
        }
    }

    /// Compact label for inline pills on result rows.
    var shortLabel: String {
        switch self {
        case .install: "Install"
        case .test: "Test"
        case .build: "Build"
        case .job: "Job"
        case .request: "Request"
        }
    }

    var systemImage: String {
        switch self {
        case .install: "arrow.down.app"
        case .test: "checklist"
        case .build: "hammer"
        case .job: "terminal"
        case .request: PCodeConductor.systemImage
        }
    }
}

/// App-side dismissals for one project in one profile. The ledgers stay
/// read-only: nothing here deletes or edits a row, it only hides closed runs
/// that finished before a cutoff. Active work is never hidden.
struct PCodeActivityDismissals: Codable, Equatable, Sendable {
    /// Closed runs that finished at or before this are hidden by Clear.
    var clearedBefore: Date?
    /// Per-group cutoffs: dismissing a session hides only the runs it already
    /// had, so its next run shows up again.
    var groups: [String: Date] = [:]

    func hides(group: String, finished: Date) -> Bool {
        if let clearedBefore, finished <= clearedBefore { return true }
        if let cutoff = groups[group], finished <= cutoff { return true }
        return false
    }

    mutating func clearAll(at date: Date) {
        let cutoff = max(clearedBefore ?? .distantPast, date)
        clearedBefore = cutoff
        groups = groups.filter { $0.value > cutoff }
    }

    mutating func dismiss(group: String, at date: Date) {
        groups[group] = max(groups[group] ?? .distantPast, date)
    }

    /// Cutoffs older than the longest window can no longer hide anything.
    mutating func prune(before date: Date) {
        if let clearedBefore, clearedBefore <= date { self.clearedBefore = nil }
        groups = groups.filter { $0.value > date }
    }

    static func key(profileID: UUID, project: String) -> String {
        "pcode.activityDismissals.\(profileID.uuidString.lowercased()).\(project)"
    }

    static func load(profileID: UUID, project: String, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key(profileID: profileID, project: project)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(profileID: UUID, project: String, defaults: UserDefaults = .standard) {
        let key = Self.key(profileID: profileID, project: project)
        guard self != Self() else { return defaults.removeObject(forKey: key) }
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}

/// Project activity as the scoped Conductor shows it: active work on top, then
/// one group per owning session with superseded failures folded in, aged out
/// and filtered by the user's dismissals. Pure so it can be tested without views.
struct PCodeProjectActivity: Equatable, Sendable {
    typealias Item = PCodeCoordinationItem

    struct Policy: Equatable, Sendable {
        /// How long a routine result (success, cancel, fixed failure) stays visible.
        var resultWindow: TimeInterval = 60 * 60
        /// How long an unresolved failure stays visible. Also how far back
        /// the default view reads, so supersession sees the whole day.
        var failureWindow: TimeInterval = 24 * 60 * 60
        /// How far back "Show older" reads.
        var historyWindow: TimeInterval = 7 * 24 * 60 * 60
        var maxGroups = 8
        var maxHistoryGroups = 40

        static let standard = Policy()
    }

    enum RunState: Equatable, Sendable {
        case passed
        case cancelled
        /// The latest run in its lane failed: needs attention.
        case failed
        /// Failed, then a later run in the same lane passed.
        case fixedLater
        /// Failed, then the lane ran again and that later run also failed.
        case retried

        var isFailure: Bool { self == .failed }
        var isFoldedFailure: Bool { self == .fixedLater || self == .retried }

        var label: String {
            switch self {
            case .passed: "passed"
            case .cancelled: "cancelled"
            case .failed: "failed"
            case .fixedLater: "failed, fixed later"
            case .retried: "failed, retried"
            }
        }
    }

    struct Run: Identifiable, Equatable, Sendable {
        let item: Item
        let kind: PCodeActivityKind
        let state: RunState
        var id: String { item.id }
        var date: Date { item.finished ?? item.created ?? .distantPast }
    }

    struct Group: Identifiable, Equatable, Sendable {
        /// The owning session ID, or `conductorGroupID` for ownerless workers.
        let id: String
        /// Newest first; always non-empty.
        let runs: [Run]

        fileprivate init(id: String, runs: [Run]) {
            precondition(!runs.isEmpty, "PCodeProjectActivity.Group requires at least one run")
            self.id = id
            self.runs = runs
        }

        var session: String? { id == PCodeProjectActivity.conductorGroupID ? nil : id }
        var latest: Run { runs[0] }
        var date: Date { latest.date }
        var unresolved: [Run] { runs.filter { $0.state.isFailure } }
        var folded: Int { runs.filter { $0.state.isFoldedFailure }.count }
        var passed: Int { runs.filter { $0.state == .passed }.count }

        /// One line describing the group, e.g. "17 runs · 5 failures fixed later".
        var summary: String {
            var parts: [String] = [runs.count == 1 ? "1 run" : "\(runs.count) runs"]
            let failing = unresolved.count
            if failing > 0 { parts.append(failing == 1 ? "1 failing" : "\(failing) failing") }
            let fixed = runs.filter { $0.state == .fixedLater }.count
            if fixed > 0 {
                parts.append(failing == 0 && latest.state == .passed && fixed == runs.count - passed
                    ? "passed after \(fixed) failed \(fixed == 1 ? "attempt" : "attempts")"
                    : "\(fixed) fixed later")
            }
            let retried = runs.filter { $0.state == .retried }.count
            if retried > 0 { parts.append("\(retried) retried") }
            return parts.joined(separator: " · ")
        }
    }

    static let conductorGroupID = "conductor"

    /// Active work, oldest first. A delegated worker job covered by an active
    /// request is folded into that request.
    let active: [Item]
    /// Result groups to show, most urgent first.
    let groups: [Group]
    /// Closed runs read but not shown: aged out, dismissed or over the cap.
    let hiddenRuns: Int
    let showingHistory: Bool

    var unresolvedFailures: Int { groups.reduce(0) { $0 + $1.unresolved.count } }
    var isEmpty: Bool { active.isEmpty && groups.isEmpty }

    /// Header text that says what's inside, e.g. "2 running · 1 failing".
    var headline: String {
        [neutralHeadline, failingHeadline].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The part of `headline` that needs attention ("1 failing"), styled separately.
    var failingHeadline: String {
        let failing = unresolvedFailures
        return failing == 0 ? "" : failing == 1 ? "1 failing" : "\(failing) failing"
    }

    /// The rest of `headline`: active work, or a quiet summary when there is none.
    var neutralHeadline: String {
        let activeSummary = Item.summary(active)
        if !activeSummary.isEmpty || unresolvedFailures > 0 { return activeSummary }
        if groups.isEmpty { return hiddenRuns > 0 ? "Nothing recent" : "" }
        let sessions = groups.count == 1 ? "1 session" : "\(groups.count) sessions"
        if groups.allSatisfy({ $0.latest.state == .passed }) { return "\(sessions) · all passed" }
        if groups.allSatisfy({ $0.latest.state == .cancelled }) { return "\(sessions) · cancelled" }
        return "\(sessions) recent"
    }

    /// How far back the reader should load closed rows.
    static func readSince(now: Date, history: Bool, policy: Policy = .standard) -> Date {
        now.addingTimeInterval(-(history ? policy.historyWindow : policy.failureWindow))
    }

    static func build(
        _ items: [Item],
        now: Date,
        dismissals: PCodeActivityDismissals = PCodeActivityDismissals(),
        history: Bool = false,
        policy: Policy = .standard
    ) -> Self {
        let requests = items.filter { $0.kind == .request }
        let activeRequests = requests.filter(\.active)
        let active = items.filter(\.active).filter { item in
            !(item.kind == .resource && activeRequests.contains { Item.matches(request: $0, resource: item) })
        }.sorted {
            let a = $0.created ?? .distantPast, b = $1.created ?? .distantPast
            return a == b ? $0.id < $1.id : a < b
        }

        // A closed worker job is the request's execution; the request already says it.
        let closed = items.filter { item in
            guard !item.active else { return false }
            if item.kind == .resource, requests.contains(where: { Item.matches(request: $0, resource: item) }) {
                return false
            }
            return true
        }

        var byGroup: [String: [Item]] = [:]
        for item in closed { byGroup[groupID(for: item), default: []].append(item) }

        var groups: [Group] = []
        var hidden = 0
        let readStart = readSince(now: now, history: history, policy: policy)
        for (id, members) in byGroup {
            let sorted = members.sorted {
                let a = date(of: $0), b = date(of: $1)
                return a == b ? $0.id > $1.id : a > b
            }
            // Supersession sees every row read, including dismissed and aged-out ones,
            // so a failure stays fixed even after the run that fixed it is cleared.
            var latestInLane: [String: RunState] = [:]
            var laneHasPass: Set<String> = []
            var runs: [Run] = []
            for item in sorted {
                let kind = PCodeActivityKind.of(item)
                let lane = lane(of: item, kind: kind)
                let state: RunState
                switch item.status {
                case "succeeded": state = .passed
                case "failed":
                    if laneHasPass.contains(lane) { state = .fixedLater }
                    else if latestInLane[lane] != nil { state = .retried }
                    else { state = .failed }
                default: state = .cancelled
                }
                if state != .cancelled, latestInLane[lane] == nil { latestInLane[lane] = state }
                if state == .passed { laneHasPass.insert(lane) }
                runs.append(Run(item: item, kind: kind, state: state))
            }

            let kept: [Run]
            if history {
                kept = runs.filter { $0.date >= readStart }
            } else {
                kept = runs.filter { run in
                    guard !dismissals.hides(group: id, finished: run.date) else { return false }
                    let age = now.timeIntervalSince(run.date)
                    return age < (run.state.isFailure ? policy.failureWindow : policy.resultWindow)
                }
            }
            if !kept.isEmpty {
                groups.append(Group(id: id, runs: kept))
                hidden += runs.count - kept.count
            } else {
                hidden += runs.count
            }
        }

        groups.sort { a, b in
            let af = !a.unresolved.isEmpty, bf = !b.unresolved.isEmpty
            if af != bf { return af }
            return a.date == b.date ? a.id < b.id : a.date > b.date
        }
        let cap = history ? policy.maxHistoryGroups : policy.maxGroups
        if groups.count > cap {
            hidden += groups[cap...].reduce(0) { $0 + $1.runs.count }
            groups = Array(groups[..<cap])
        }
        return Self(active: active, groups: groups, hiddenRuns: hidden, showingHistory: history)
    }

    /// The session a closed run belongs to: its requester for requests, its
    /// session for jobs, and one shared Conductor group for ownerless workers.
    static func groupID(for item: Item) -> String {
        if item.kind == .resource, item.isDelegatedWorker || Item.isExecutorSessionID(item.session) {
            return item.linkedRequesterSessions.first ?? conductorGroupID
        }
        if item.session.isEmpty || Item.isExecutorSessionID(item.session) { return conductorGroupID }
        return item.session
    }

    /// Runs that answer the same question. A passing test run on `app-build`
    /// doesn't mean an install that failed there landed, so installs get their own lane.
    static func lane(of item: Item, kind: PCodeActivityKind) -> String {
        switch kind {
        case .request: "request:\(item.target)"
        case .install: "install:\(item.target)"
        default: "job:\(item.target)"
        }
    }

    private static func date(of item: Item) -> Date {
        item.finished ?? item.created ?? .distantPast
    }

    /// Compact age like "now", "12m", "3h", "2d".
    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }
}
