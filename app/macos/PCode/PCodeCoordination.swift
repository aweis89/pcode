import Foundation
import SQLite3
import SwiftUI

/// One logical unit of active project work for compact sidebar summaries.
struct PCodeCoordinationUnit: Equatable, Sendable {
    let target: String
    let fallbackKind: String
    let statusLabel: String
    let waiting: Bool
    let waitingOnResource: Bool
    let requestCount: Int
}

/// A request and its executor's resource lease are distinct records. Only link a
/// resource job to a request when `resource_jobs.session_id == requests.executor_id`
/// (and `job_id` matches once bound), never from a matching `jN` alone.
struct PCodeCoordinationItem: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case request, resource }
    struct Milestone: Equatable, Sendable {
        let label: String
        let date: Date
    }

    let kind: Kind
    let key: String
    let project: String
    let session: String
    let status: String
    let target: String
    let purpose: String
    let job: String
    let executor: String
    let batch: String
    let origin: String
    let evidence: String
    let observedRevision: String
    let inclusion: String
    let created: Date?
    let claimed: Date?
    let started: Date?
    let released: Date?
    let finished: Date?

    // Cross-record links populated by `link(_:extraRequests:extraResources:)`.
    var isDelegatedWorker: Bool = false
    var workerBatch: String = ""
    var requesterSessions: [String] = []
    var linkedJobStatus: String = ""
    var linkedJobResource: String = ""
    var linkedJobStarted: Date? = nil
    var linkedJobFinished: Date? = nil

    var id: String { "\(kind.rawValue):\(key)" }

    /// `delegate_operation` creates ephemeral `uuid4().hex` executor IDs (32 hex chars,
    /// no hyphens), never real hyphenated pcode session IDs.
    static func isExecutorSessionID(_ raw: String) -> Bool {
        raw.count == 32 && raw.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
        }
    }

    static func matches(request: PCodeCoordinationItem, resource: PCodeCoordinationItem) -> Bool {
        guard request.kind == .request, resource.kind == .resource,
              request.project == resource.project,
              !request.executor.isEmpty,
              resource.session == request.executor
        else { return false }
        return request.job.isEmpty || request.job == resource.job
    }

    var roleLabel: String {
        switch kind {
        case .request: "Request"
        case .resource: isDelegatedWorker ? "Worker" : "Job"
        }
    }

    /// Clickable owner/requester session ID for this record; `nil` for executor workers.
    var ownerSessionLink: String? {
        guard !session.isEmpty, !Self.isExecutorSessionID(session) else { return nil }
        if kind == .resource && isDelegatedWorker { return nil }
        return session
    }

    /// Unique clickable requester session IDs resolved from matching requests.
    var linkedRequesterSessions: [String] {
        requesterSessions.filter { !$0.isEmpty && !Self.isExecutorSessionID($0) }
    }

    var isVerifying: Bool {
        kind == .request && status == "active" && (
            released != nil
                || (!linkedJobStatus.isEmpty && linkedJobStatus != "waiting" && linkedJobStatus != "running")
        )
    }

    var waitingOnResource: Bool {
        switch kind {
        case .resource: status == "waiting"
        case .request: status == "active" && released == nil && linkedJobStatus == "waiting"
        }
    }

    var waiting: Bool {
        switch kind {
        case .resource: status == "waiting"
        case .request: status == "pending" || waitingOnResource
        }
    }

    var active: Bool {
        switch kind {
        case .resource: status == "waiting" || status == "running"
        case .request: status == "pending" || status == "active" || status == "cancelling"
        }
    }

    var displayStatus: String {
        switch kind {
        case .resource:
            return status == "waiting" ? "waiting on resource" : status
        case .request:
            switch status {
            case "pending", "cancelling":
                return status
            case "active":
                if isVerifying { return "verifying" }
                if linkedJobStatus == "waiting" {
                    if !linkedJobResource.isEmpty && linkedJobResource != target {
                        return "waiting on \(linkedJobResource)"
                    }
                    return "waiting on resource"
                }
                if linkedJobStatus == "running" || !executor.isEmpty { return "running" }
                return claimed != nil ? "claimed" : "active"
            default:
                return status
            }
        }
    }

    var latestMilestone: Milestone? {
        if let finished { return Milestone(label: "Finished", date: finished) }
        if let released { return Milestone(label: "Released", date: released) }
        if let claimed { return Milestone(label: "Claimed", date: claimed) }
        if let created { return Milestone(label: "Created", date: created) }
        return nil
    }

    /// Actual run duration (excluding wait and post-release verification).
    /// Returns `nil` when a request was cancelled before its linked job started.
    func runDuration(now: Date? = nil) -> TimeInterval? {
        switch kind {
        case .resource:
            guard let started, let end = finished ?? (active ? now : nil) else { return nil }
            return max(0, end.timeIntervalSince(started))
        case .request:
            let runStart: Date? = if !linkedJobStatus.isEmpty {
                linkedJobStarted ?? (linkedJobStatus == "running" ? started : nil)
            } else {
                started
            }
            let runEnd: Date? = linkedJobFinished ?? released ?? finished ?? (active ? now : nil)
            guard let runStart, let runEnd else { return nil }
            return max(0, runEnd.timeIntervalSince(runStart))
        }
    }

    func timing(now: Date) -> String {
        switch kind {
        case .resource:
            let end = finished ?? (active ? now : nil)
            var parts: [String] = []
            if let created, let until = started ?? end {
                parts.append("Wait \(PCodePeekToolCall.formatDuration(max(0, until.timeIntervalSince(created))))")
            }
            if let elapsed = runDuration(now: now) {
                parts.append("Run \(PCodePeekToolCall.formatDuration(elapsed))")
            }
            return parts.joined(separator: " · ")

        case .request:
            let runStart: Date? = if !linkedJobStatus.isEmpty {
                linkedJobStarted ?? (linkedJobStatus == "running" ? started : nil)
            } else {
                started
            }
            let runEnd: Date? = linkedJobFinished ?? released ?? finished ?? (active ? now : nil)
            let waitEnd = runStart ?? runEnd ?? finished ?? (active ? now : nil)
            var parts: [String] = []
            if let created, let waitEnd {
                parts.append("Wait \(PCodePeekToolCall.formatDuration(max(0, waitEnd.timeIntervalSince(created))))")
            }
            if let elapsed = runDuration(now: now) {
                parts.append("Run \(PCodePeekToolCall.formatDuration(elapsed))")
            }
            if let released, let verifyEnd = finished ?? (active ? now : nil) {
                let elapsed = max(0, verifyEnd.timeIntervalSince(released))
                if finished == nil || elapsed >= 0.2 {
                    parts.append("Verify \(PCodePeekToolCall.formatDuration(elapsed))")
                }
            }
            return parts.joined(separator: " · ")
        }
    }

    /// Link requests and their delegated worker resource jobs in both directions.
    static func link(
        _ items: [PCodeCoordinationItem],
        extraRequests: [PCodeCoordinationItem] = [],
        extraResources: [PCodeCoordinationItem] = []
    ) -> [PCodeCoordinationItem] {
        var requestsByExecutor: [String: [PCodeCoordinationItem]] = [:]
        for item in items where item.kind == .request && !item.executor.isEmpty {
            requestsByExecutor[item.executor, default: []].append(item)
        }
        for item in extraRequests where item.kind == .request && !item.executor.isEmpty {
            requestsByExecutor[item.executor, default: []].append(item)
        }
        var resourcesBySession: [String: [PCodeCoordinationItem]] = [:]
        for item in items where item.kind == .resource && !item.session.isEmpty {
            resourcesBySession[item.session, default: []].append(item)
        }
        for item in extraResources where item.kind == .resource && !item.session.isEmpty {
            resourcesBySession[item.session, default: []].append(item)
        }
        return items.map { item in
            var copy = item
            switch item.kind {
            case .resource:
                let matching = (requestsByExecutor[item.session] ?? []).filter { matches(request: $0, resource: item) }
                if !matching.isEmpty {
                    copy.isDelegatedWorker = true
                    if copy.workerBatch.isEmpty {
                        copy.workerBatch = matching.first(where: { !$0.batch.isEmpty })?.batch ?? ""
                    }
                    var seen = Set(copy.requesterSessions)
                    for req in matching where !req.session.isEmpty && seen.insert(req.session).inserted {
                        copy.requesterSessions.append(req.session)
                    }
                } else if Self.isExecutorSessionID(item.session) {
                    copy.isDelegatedWorker = true
                }
            case .request:
                if let job = (resourcesBySession[item.executor] ?? []).first(where: { matches(request: item, resource: $0) }) {
                    copy.linkedJobStatus = job.status
                    copy.linkedJobResource = job.target
                    copy.linkedJobStarted = job.started
                    copy.linkedJobFinished = job.finished
                }
            }
            return copy
        }
    }

    /// Collapse shared batches and their delegated worker jobs into distinct active units
    /// so the sidebar never double-counts a batch's requests and its execution job.
    static func activeUnits(_ items: [PCodeCoordinationItem]) -> [PCodeCoordinationUnit] {
        let linked = link(items.filter(\.active))
        let activeRequests = linked.filter { $0.kind == .request }
        let activeResources = linked.filter { $0.kind == .resource }

        var requestGroups: [[PCodeCoordinationItem]] = []
        var batchIndex: [String: Int] = [:]
        for req in activeRequests {
            if !req.batch.isEmpty, let index = batchIndex[req.batch] {
                requestGroups[index].append(req)
            } else {
                if !req.batch.isEmpty { batchIndex[req.batch] = requestGroups.count }
                requestGroups.append([req])
            }
        }

        var coveredResourceIDs: Set<String> = []
        var units: [PCodeCoordinationUnit] = []
        for group in requestGroups {
            let matchingJobs = activeResources.filter { job in
                group.contains { matches(request: $0, resource: job) }
            }
            for job in matchingJobs { coveredResourceIDs.insert(job.id) }
            let resourceTarget = matchingJobs.first(where: { !$0.target.isEmpty })?.target
                ?? group.first(where: { !$0.linkedJobResource.isEmpty })?.linkedJobResource
                ?? group.first(where: { !$0.target.isEmpty })?.target
                ?? ""

            let statusLabel: String
            let isWaiting: Bool
            let isWaitingOnResource: Bool
            if group.allSatisfy({ $0.status == "cancelling" }) {
                statusLabel = "Cancelling"
                isWaiting = false
                isWaitingOnResource = false
            } else if group.contains(where: \.isVerifying) {
                statusLabel = "Verifying"
                isWaiting = false
                isWaitingOnResource = false
            } else if group.contains(where: \.waitingOnResource) {
                statusLabel = resourceTarget.isEmpty ? "Waiting on resource" : "Waiting on \(resourceTarget)"
                isWaiting = true
                isWaitingOnResource = true
            } else if group.contains(where: { $0.linkedJobStatus == "running" || !$0.executor.isEmpty }) {
                statusLabel = "Running"
                isWaiting = false
                isWaitingOnResource = false
            } else if group.contains(where: { $0.claimed != nil }) {
                statusLabel = "Claimed"
                isWaiting = false
                isWaitingOnResource = false
            } else if group.allSatisfy({ $0.status == "pending" }) {
                statusLabel = "Pending"
                isWaiting = true
                isWaitingOnResource = false
            } else {
                statusLabel = "Active"
                isWaiting = false
                isWaitingOnResource = false
            }

            units.append(PCodeCoordinationUnit(
                target: resourceTarget,
                fallbackKind: "Request",
                statusLabel: statusLabel,
                waiting: isWaiting,
                waitingOnResource: isWaitingOnResource,
                requestCount: group.count
            ))
        }

        for job in activeResources where !coveredResourceIDs.contains(job.id) {
            let isWaiting = job.waiting
            units.append(PCodeCoordinationUnit(
                target: job.target,
                fallbackKind: job.roleLabel,
                statusLabel: isWaiting
                    ? (job.target.isEmpty ? "Waiting on resource" : "Waiting on \(job.target)")
                    : job.status.capitalized,
                waiting: isWaiting,
                waitingOnResource: isWaiting,
                requestCount: 0
            ))
        }
        return units
    }

    static func summary(_ items: [PCodeCoordinationItem]) -> String {
        let units = activeUnits(items)
        guard !units.isEmpty else { return "" }
        if units.count == 1, let only = units.first {
            if only.waitingOnResource { return only.statusLabel }
            let name = only.target.isEmpty ? only.fallbackKind : only.target
            return "\(only.statusLabel) · \(name)"
        }
        let waiting = units.filter(\.waiting).count
        let busy = units.count - waiting
        return [busy > 0 ? "\(busy) active" : nil, waiting > 0 ? "\(waiting) waiting" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The runner and coordinator own both databases. An uninitialized profile,
/// busy writer or old schema must never require the app to create or migrate one.
struct PCodeCoordinationLedger: Sendable {
    typealias Item = PCodeCoordinationItem
    let profileID: UUID
    let requestsPath: String
    let resourcesPath: String

    init(profileID: UUID, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.profileID = profileID
        let directory = PCodeConductor.directoryPath(profileID: profileID, environment: environment)
        requestsPath = directory + "/coordination.sqlite3"
        let base = PCodeConductor.baseDirectoryPath(environment: environment)
        resourcesPath = (base as NSString).deletingLastPathComponent + "/resources.sqlite3"
    }

    func active() -> [Item] {
        let rows = (read(.resource) + read(.request))
            .sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
        return Item.link(rows)
    }

    /// Closed rows that finished since `since`, newest first. Grouping, supersession
    /// and caps happen in `PCodeProjectActivity`; `limit` only bounds a runaway ledger.
    func recent(project: String, since: Date, limit: Int = 500, link: Bool = true) -> [Item] {
        let rows = read(.resource, recentFor: project, since: since, limit: limit)
            + read(.request, recentFor: project, since: since, limit: limit)
        let sorted = rows.sorted {
            ($0.finished ?? $0.created ?? .distantPast) > ($1.finished ?? $1.created ?? .distantPast)
        }
        return link ? Item.link(sorted) : sorted
    }

    func requests(project: String, matchingExecutors executors: [String]) -> [Item] {
        let unique = Array(Set(executors.filter { !$0.isEmpty })).sorted()
        guard !unique.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let sql = "SELECT * FROM requests WHERE workspace = ? AND executor_id IN (\(placeholders))"
        return query(.request, sql: sql, parameters: [project] + unique)
    }

    func resources(project: String, matchingSessions sessions: [String]) -> [Item] {
        let unique = Array(Set(sessions.filter { !$0.isEmpty })).sorted()
        guard !unique.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let sql = """
            SELECT * FROM resource_jobs
            WHERE profile_id = ? COLLATE NOCASE AND workspace = ? AND session_id IN (\(placeholders))
            """
        return query(.resource, sql: sql, parameters: [profileID.uuidString, project] + unique)
    }

    private func read(
        _ kind: Item.Kind, recentFor project: String? = nil, since: Date = .distantPast, limit: Int = 0
    ) -> [Item] {
        let resource = kind == .resource
        var sql = resource ? "SELECT * FROM resource_jobs WHERE profile_id = ? COLLATE NOCASE AND "
                           : "SELECT * FROM requests WHERE "
        var parameters = resource ? [profileID.uuidString] : []
        if let project {
            // Both writers store UTC `isoformat()`, so a second-precision UTC prefix
            // compares correctly as text whatever the fraction or offset suffix.
            let cutoff = max(since, Date(timeIntervalSince1970: 0))
                .formatted(Date.ISO8601FormatStyle(timeZone: .gmt))
            parameters += [project, String(cutoff.prefix(19)), String(max(1, limit))]
            sql += "workspace = ? AND status IN ('succeeded','failed','cancelled')"
            sql += " AND COALESCE(NULLIF(finished_at,''),created_at) >= ?"
            sql += " ORDER BY COALESCE(NULLIF(finished_at,''),created_at) DESC LIMIT CAST(? AS INTEGER)"
        } else {
            sql += resource ? "status IN ('waiting','running')" : "status IN ('pending','active','cancelling')"
        }
        return query(kind, sql: sql, parameters: parameters)
    }

    private func query(_ kind: Item.Kind, sql: String, parameters: [String]) -> [Item] {
        let resource = kind == .resource
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(resource ? resourcesPath : requestsPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        else { return [] }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        for (i, value) in parameters.enumerated() {
            sqlite3_bind_text(statement, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        // Older coordinators have no executor, job or lifecycle columns.
        var columns: [String: Int32] = [:]
        for i in 0..<sqlite3_column_count(statement) {
            columns[String(cString: sqlite3_column_name(statement, i))] = i
        }
        func text(_ name: String) -> String {
            guard let index = columns[name], let value = sqlite3_column_text(statement, index) else { return "" }
            return String(cString: value)
        }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        func date(_ name: String) -> Date? {
            let raw = text(name)
            guard !raw.isEmpty else { return nil }
            return (try? fractional.parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
        }
        var result: [Item] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard !text("id").isEmpty, !text("workspace").isEmpty else { continue }
            // A killed supervisor may leave a stale row until the next queue access.
            // The ledger is read-only here; only the Python runner can release a lease.
            if resource, ["waiting", "running"].contains(text("status")),
               let pid = Int32(text("pid")), pid > 1,
               kill(pid, 0) < 0, errno == ESRCH, kill(-pid, 0) < 0, errno == ESRCH {
                continue
            }
            result.append(Item(
                kind: kind, key: text("id"), project: text("workspace"), session: text("session_id"),
                status: text("status"), target: text(resource ? "resource" : "target"),
                purpose: text(resource ? "purpose" : "outcome"), job: text("job_id"),
                executor: text("executor_id"), batch: text("batch_id"), origin: text("origin"),
                evidence: text("evidence"), observedRevision: text("observed_revision"), inclusion: text("inclusion"),
                created: date("created_at"), claimed: date("claimed_at"), started: date("started_at"),
                released: date("released_at"), finished: date("finished_at")
            ))
        }
        return result
    }
}

/// Coalesce sidebar reads across all visible folders. Only the scoped Conductor
/// (or a requester seeing an active request disappear) needs completed records.
actor PCodeCoordinationReader {
    static let shared = PCodeCoordinationReader()
    typealias Item = PCodeCoordinationItem
    private struct Subscription {
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var stamps: [PCodeJournalStamp?] = []
        var refreshed = Date.distantPast
    }
    private var subscriptions: [UUID: Subscription] = [:]
    private var timer: Task<Void, Never>?
    private var cache: [UUID: (until: Date, rows: [Item])] = [:]
    private let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    /// One metadata check per profile, not one SQLite poll per mounted folder.
    /// Keep collapsed and background subscribers live: their badges still matter.
    func changes(profileID: UUID) -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(profileID, id: id) }
        }
        subscriptions[profileID, default: Subscription()].listeners[id] = continuation
        if !check(profileID) { continuation.yield(()) }
        if timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3), tolerance: .milliseconds(300)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    await self.tick()
                }
            }
        }
        return stream
    }

    private func remove(_ profileID: UUID, id: UUID) {
        subscriptions[profileID]?.listeners.removeValue(forKey: id)
        if subscriptions[profileID]?.listeners.isEmpty == true {
            subscriptions.removeValue(forKey: profileID)
            cache.removeValue(forKey: profileID)
        }
        if subscriptions.isEmpty {
            timer?.cancel()
            timer = nil
        }
    }

    func projectPath(for path: String) -> String {
        PCodeFolderTrust.shared.resolveScope(for: path).path
    }

    private func tick() {
        for profileID in subscriptions.keys { _ = check(profileID) }
    }

    /// Include WAL commits. A forced refresh also retries busy reads and detects
    /// changes with identical metadata (or a changed worktree association).
    func check(_ profileID: UUID, now: Date = Date()) -> Bool {
        guard var subscription = subscriptions[profileID] else { return false }
        let ledger = PCodeCoordinationLedger(profileID: profileID, environment: environment)
        let stamps = [ledger.requestsPath, ledger.resourcesPath].flatMap {
            [PCodeJournalStamp(path: $0), PCodeJournalStamp(path: $0 + "-wal")]
        }
        guard stamps != subscription.stamps || abs(now.timeIntervalSince(subscription.refreshed)) >= 30 else { return false }
        subscription.stamps = stamps
        subscription.refreshed = now
        subscriptions[profileID] = subscription
        cache.removeValue(forKey: profileID)
        for listener in subscription.listeners.values { listener.yield(()) }
        return true
    }

    /// `detail` reads closed rows back to `PCodeProjectActivity.readSince` (a day, or
    /// a week with `history`). The sidebar reads them only for watched requests that
    /// just closed, and only the last few minutes.
    func snapshot(
        path: String, profileID: UUID, detail: Bool, watching: Set<String>,
        history: Bool = false, now: Date = Date()
    ) -> [Item] {
        let ledger = PCodeCoordinationLedger(profileID: profileID, environment: environment)
        let all: [Item]
        if let entry = cache[profileID], entry.until > Date() {
            all = entry.rows
        } else {
            all = ledger.active()
            cache[profileID] = (Date().addingTimeInterval(2.9), all)
        }
        guard detail || !all.isEmpty || !watching.isEmpty else { return [] }
        let project = projectPath(for: path)
        let active = all.filter { $0.project == project }
        guard detail || !watching.isSubset(of: active.map(\.id)) else { return active }
        let since = detail
            ? PCodeProjectActivity.readSince(now: now, history: history)
            : now.addingTimeInterval(-15 * 60)
        let recent = ledger.recent(project: project, since: since, limit: detail ? 500 : 20, link: false)
        // A runner can finish between the cached snapshot and this read.
        let closed = Set(recent.map(\.id))
        let combined = active.filter { !closed.contains($0.id) } + recent
        guard detail else { return Item.link(combined) }
        var requestsByExecutor: [String: [Item]] = [:]
        var resourcesBySession: [String: [Item]] = [:]
        for item in combined {
            if item.kind == .request, !item.executor.isEmpty {
                requestsByExecutor[item.executor, default: []].append(item)
            } else if item.kind == .resource, !item.session.isEmpty {
                resourcesBySession[item.session, default: []].append(item)
            }
        }
        // Only non-UUID worker session IDs can match a Conductor request's executor_id.
        let unmatchedResourceSessions = Array(Set(combined.compactMap { job -> String? in
            guard job.kind == .resource, !job.session.isEmpty,
                  Item.isExecutorSessionID(job.session) || UUID(uuidString: job.session) == nil,
                  !(requestsByExecutor[job.session] ?? []).contains(where: { Item.matches(request: $0, resource: job) })
            else { return nil }
            return job.session
        }))
        let unmatchedRequestExecutors = Array(Set(combined.compactMap { req -> String? in
            guard req.kind == .request, !req.executor.isEmpty,
                  !(resourcesBySession[req.executor] ?? []).contains(where: { Item.matches(request: req, resource: $0) })
            else { return nil }
            return req.executor
        }))
        let extraRequests = ledger.requests(project: project, matchingExecutors: unmatchedResourceSessions)
        let extraResources = ledger.resources(project: project, matchingSessions: unmatchedRequestExecutors)
        return Item.link(combined, extraRequests: extraRequests, extraResources: extraResources)
    }
}

struct PCodeCoordinationView: View {
    private struct TaskKey: Equatable {
        let profileID: UUID
        let path: String
        let detail: Bool
        let history: Bool
    }

    @ObservedObject var workspace: PCodeWorkspace
    let path: String
    let profileID: UUID
    let detail: Bool
    @State private var items: [PCodeCoordinationItem] = []
    @State private var dismissals = PCodeActivityDismissals()
    @State private var project = ""
    @State private var loadedProfileID: UUID?
    @State private var history = false
    @State private var loadedHistory = false
    @State private var timelineAnchor = Date()
    @State private var openGroups: Set<String> = []
    @State private var openRuns: Set<String> = []

    var body: some View {
        let active = items.filter(\.active)
        VStack(alignment: .leading, spacing: 0) {
            if detail {
                if !items.isEmpty || history || loadedHistory {
                    // Ages out results and refreshes "12m ago" without polling the ledger faster.
                    TimelineView(.periodic(from: timelineAnchor, by: 30)) { tick in
                        // The header always describes the default view, even while showing history.
                        let recent = PCodeProjectActivity.build(items, now: tick.date, dismissals: dismissals)
                        let activity = loadedHistory
                            ? PCodeProjectActivity.build(items, now: tick.date, dismissals: dismissals, history: true)
                            : recent
                        if !recent.isEmpty || recent.hiddenRuns > 0 || loadedHistory {
                            disclosure(activity, header: recent, now: tick.date)
                        }
                    }
                }
            } else if !active.isEmpty {
                Button {
                    workspace.openConductor(forProject: path)
                    workspace.conductor.expandedCoordinationPath = path
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: PCodeConductor.systemImage).foregroundStyle(Color.accentColor)
                        Text(PCodeCoordinationItem.summary(active)).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 9))
                    }
                    .padding(.horizontal, 14).frame(height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show project activity in Conductor")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .task(id: TaskKey(profileID: profileID, path: path, detail: detail, history: history)) {
            if detail {
                let resolved = await PCodeCoordinationReader.shared.projectPath(for: path)
                guard !Task.isCancelled else { return }
                if project != resolved || loadedProfileID != profileID {
                    project = resolved
                    loadedProfileID = profileID
                    dismissals = .load(profileID: profileID, project: resolved)
                }
            }
            let changes = await PCodeCoordinationReader.shared.changes(profileID: profileID)
            for await _ in changes {
                guard !Task.isCancelled else { return }
                let selected = workspace.selectedPane?.sessionID
                let watching = Set(items.filter {
                    !detail && $0.kind == .request && $0.active && $0.session == selected
                }.map(\.id))
                let next = await PCodeCoordinationReader.shared.snapshot(
                    path: path, profileID: profileID, detail: detail, watching: watching, history: history
                )
                guard !Task.isCancelled else { return }
                if let result = next.first(where: { !$0.active && watching.contains($0.id) }),
                   workspace.selectedPane?.sessionID == result.session {
                    workspace.selectedPane?.composer.showToast("Request \(result.key.prefix(8)) \(result.status)")
                }
                let visible = detail ? next : next.filter(\.active)
                if items != visible { items = visible }
                if loadedHistory != history { loadedHistory = history }
            }
        }
    }

    // MARK: Disclosure

    @ViewBuilder
    private func disclosure(_ activity: PCodeProjectActivity, header: PCodeProjectActivity, now: Date) -> some View {
        let expanded = workspace.conductor.expandedCoordinationPath == path
        let failing = header.unresolvedFailures > 0
        Button {
            workspace.conductor.expandedCoordinationPath = expanded ? nil : path
        } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                Text("Project activity").fontWeight(.medium).foregroundStyle(.primary)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                if !header.active.isEmpty {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                }
                if failing {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                let neutral = header.neutralHeadline
                let separator = neutral.isEmpty || !failing ? "" : " · "
                (Text(neutral + separator) + Text(header.failingHeadline).foregroundColor(.red))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Hide project activity" : "Show project activity")
        if expanded {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !activity.active.isEmpty {
                        sectionLabel("Active")
                        TimelineView(.animation(minimumInterval: 1)) { tick in
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(activity.active) { item in activeRow(item, now: tick.date) }
                            }
                        }
                    }
                    resultsHeader(activity)
                    if activity.groups.isEmpty {
                        emptyState(activity)
                    } else {
                        ForEach(activity.groups) { group in groupRow(group, now: now) }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
        }
        Divider()
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 9.5, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(.tertiary)
            .padding(.top, 8).padding(.bottom, 3)
    }

    private func resultsHeader(_ activity: PCodeProjectActivity) -> some View {
        HStack(spacing: 10) {
            sectionLabel(activity.showingHistory ? "Last 7 days" : "Recent results")
            Spacer()
            Group {
                if activity.showingHistory {
                    Button("Show recent") { setHistory(false) }
                } else {
                    Button("Show older") { setHistory(true) }
                        .help("Show the last 7 days, including aged-out and cleared runs")
                    if !activity.groups.isEmpty {
                        Button("Clear") {
                            let cutoff = max(Date(), activity.groups.map(\.date).max() ?? .distantPast)
                            mutateDismissals { $0.clearAll(at: cutoff) }
                        }
                        .help("Hide these results. Active work and new runs still show.")
                    }
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .padding(.top, 5)
        }
    }

    @ViewBuilder
    private func emptyState(_ activity: PCodeProjectActivity) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle").foregroundStyle(.tertiary)
            Text(activity.showingHistory ? "No runs in the last 7 days." : "No new results.")
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
    }

    // MARK: Active

    private func activeRow(_ item: PCodeCoordinationItem, now: Date) -> some View {
        let kind = PCodeActivityKind.of(item)
        let open = openRuns.contains(item.id)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: item.waiting ? "hourglass" : "circle.dotted.circle")
                    .symbolEffect(.pulse, isActive: !item.waiting)
                    .foregroundStyle(item.waiting ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
                    .frame(width: 14)
                kindBadge(kind, item: item)
                Text(item.displayStatus).foregroundStyle(Color.accentColor)
                Spacer(minLength: 6)
                Text(item.timing(now: now)).monospacedDigit().lineLimit(1)
            }
            .fontWeight(.medium)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                let hasOwner = item.ownerSessionLink != nil
                    || (item.kind == .resource && !item.linkedRequesterSessions.isEmpty)
                    || !item.session.isEmpty
                if !item.purpose.isEmpty {
                    Text(item.purpose).foregroundStyle(.primary).lineLimit(open ? nil : 1).truncationMode(.tail)
                        .layoutPriority(1)
                        .help(item.purpose)
                    if hasOwner { Text("·").foregroundStyle(.tertiary) }
                }
                if hasOwner { ownerLink(for: item).layoutPriority(-1) }
                Spacer(minLength: 6)
                detailsToggle(item.id)
            }
            .padding(.leading, 20)
            if open { recordDetails(item, now: now).padding(.leading, 20) }
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .padding(.bottom, 4)
    }

    // MARK: Results

    private func groupRow(_ group: PCodeProjectActivity.Group, now: Date) -> some View {
        let open = openGroups.contains(group.id)
        let failing = group.unresolved.first
        let headline = failing ?? group.latest
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    toggle(&openGroups, group.id)
                } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold)).frame(width: 10, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Hide runs" : "Show runs")
                .help(open ? "Hide runs" : "Show runs")
                stateGlyph(failing != nil ? .failed : group.latest.state)
                groupTitle(group)
                Spacer(minLength: 6)
                Text(PCodeProjectActivity.age(group.date, now: now)).monospacedDigit().foregroundStyle(.tertiary)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                if !loadedHistory {
                    Button {
                        mutateDismissals { $0.dismiss(group: group.id, at: group.date) }
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)).frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Dismiss session results")
                    .help("Dismiss this session's results. Its next run shows again.")
                }
            }
            HStack(spacing: 6) {
                kindPill(headline.kind, failed: failing != nil)
                Text(failing != nil ? "Failed: \(runTitle(headline))" : runTitle(headline))
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(failing != nil ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            }
            .padding(.leading, 36)
            .help(runTitle(headline))
            if group.runs.count > 1 {
                Text(group.summary)
                    .foregroundStyle(group.unresolved.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.red.opacity(0.8)))
                    .padding(.leading, 36)
            }
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(group.runs) { run in runRow(run, now: now) }
                }
                .padding(.leading, 30).padding(.top, 3)
            }
        }
        .padding(.vertical, 6)
        .overlay(alignment: .top) { Divider().opacity(0.6) }
    }

    @ViewBuilder
    private func groupTitle(_ group: PCodeProjectActivity.Group) -> some View {
        if let session = group.session {
            Button { openOwner(session) } label: {
                Text(sessionTitle(session)).fontWeight(.medium).foregroundStyle(.primary).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Open session \(session)")
        } else {
            Text("Conductor workers").fontWeight(.medium).foregroundStyle(.primary)
        }
    }

    private func runRow(_ run: PCodeProjectActivity.Run, now: Date) -> some View {
        let open = openRuns.contains(run.id)
        let muted = run.state.isFoldedFailure || run.state == .cancelled
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                toggle(&openRuns, run.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    stateGlyph(run.state)
                    Image(systemName: run.kind.systemImage).frame(width: 12).foregroundStyle(.tertiary)
                    Text(runTitle(run)).lineLimit(open ? nil : 1).truncationMode(.tail)
                        .foregroundStyle(run.state.isFailure ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                    if run.state.isFoldedFailure {
                        Text(run.state == .fixedLater ? "fixed later" : "retried").foregroundStyle(.tertiary)
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 6)
                    Text([duration(run.item), PCodeProjectActivity.age(run.date, now: now)]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .monospacedDigit().foregroundStyle(.tertiary)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(run.kind.label) \(run.state.label). Click for details.")
            if open { recordDetails(run.item, now: now).padding(.leading, 34).padding(.bottom, 4) }
        }
        .opacity(muted ? 0.6 : 1)
        .padding(.vertical, 2)
    }

    // MARK: Pieces

    private func kindBadge(_ kind: PCodeActivityKind, item: PCodeCoordinationItem) -> some View {
        HStack(spacing: 4) {
            Image(systemName: kind.systemImage)
            Text(item.target.isEmpty ? kind.label : "\(kind.label) · \(item.target)")
                .lineLimit(1)
        }
        .foregroundStyle(.primary)
        .help(item.target)
    }

    private func kindPill(_ kind: PCodeActivityKind, failed: Bool = false) -> some View {
        let tint: Color? = if failed {
            .red
        } else {
            switch kind {
            case .install: .green
            case .request: .accentColor
            case .test, .build, .job: nil
            }
        }
        return HStack(spacing: 3) {
            Image(systemName: kind.systemImage).font(.system(size: 8.5, weight: .medium))
            Text(kind.shortLabel).font(.system(size: 9.5, weight: .medium))
        }
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(
            (tint?.opacity(0.13) ?? Color.primary.opacity(0.06)),
            in: Capsule()
        )
        .fixedSize()
    }

    private func stateGlyph(_ state: PCodeProjectActivity.RunState) -> some View {
        let (name, color): (String, Color) = switch state {
        case .passed: ("checkmark.circle.fill", .green)
        case .failed: ("xmark.octagon.fill", .red)
        case .fixedLater, .retried: ("arrow.uturn.forward.circle", .secondary)
        case .cancelled: ("minus.circle", .secondary)
        }
        return Image(systemName: name).foregroundStyle(color.opacity(state == .passed ? 0.85 : 1)).frame(width: 14)
    }

    private func ownerLink(for item: PCodeCoordinationItem) -> some View {
        HStack(spacing: 6) {
            if let owner = item.ownerSessionLink {
                sessionLink(owner)
            } else if item.kind == .resource, !item.linkedRequesterSessions.isEmpty {
                Text("Worker for")
                ForEach(item.linkedRequesterSessions, id: \.self) { sid in sessionLink(sid) }
            } else if !item.session.isEmpty {
                Text("Worker \(item.session.prefix(8))").help(item.session)
            }
        }
    }

    /// A one-line, truncating session title that opens the session.
    private func sessionLink(_ id: String) -> some View {
        Button { openOwner(id) } label: {
            Text(sessionTitle(id)).lineLimit(1).truncationMode(.tail).foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .help("Open session \(id)")
    }

    private func detailsToggle(_ id: String) -> some View {
        Button(openRuns.contains(id) ? "Less" : "Details") { toggle(&openRuns, id) }
            .buttonStyle(.plain).foregroundStyle(.tertiary)
    }

    /// The full ledger record, for when the summary isn't enough.
    private func recordDetails(_ item: PCodeCoordinationItem, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if item.kind == .request, let owner = item.ownerSessionLink {
                HStack(spacing: 4) {
                    Text("Requester")
                    Button(sessionTitle(owner)) { openOwner(owner) }.buttonStyle(.link).help(owner)
                }
            }
            if item.kind == .resource, !item.linkedRequesterSessions.isEmpty {
                HStack(spacing: 6) {
                    Text(item.linkedRequesterSessions.count == 1 ? "Requester" : "Requesters")
                    ForEach(item.linkedRequesterSessions, id: \.self) { sid in
                        Button(String(sid.prefix(8))) { openOwner(sid) }.buttonStyle(.link).help(sid)
                    }
                }
            }
            let timing = item.timing(now: now)
            if !timing.isEmpty { Text(timing).monospacedDigit() }
            Text(links(item)).textSelection(.enabled)
            if !item.origin.isEmpty && item.origin != item.project {
                Text(item.origin).lineLimit(1).truncationMode(.middle).help(item.origin)
            }
            if let milestone = item.latestMilestone {
                Text("\(milestone.label) \(milestone.date.formatted())")
            }
            if !item.observedRevision.isEmpty { Text("Observed \(item.observedRevision)").textSelection(.enabled) }
            if !item.inclusion.isEmpty { Text(item.inclusion).textSelection(.enabled) }
            if !item.evidence.isEmpty { Text(item.evidence).textSelection(.enabled).foregroundStyle(.primary) }
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func runTitle(_ run: PCodeProjectActivity.Run) -> String {
        if !run.item.purpose.isEmpty { return run.item.purpose }
        return run.item.target.isEmpty ? run.kind.label : "\(run.kind.label) · \(run.item.target)"
    }

    private func duration(_ item: PCodeCoordinationItem) -> String {
        guard let elapsed = item.runDuration() else { return "" }
        return PCodePeekToolCall.formatDuration(elapsed)
    }

    private func sessionTitle(_ id: String) -> String {
        let profiles = PCodeProfileStore.shared
        if let pane = workspace.panes.first(where: {
            $0.sessionID == id && profiles.profile(forProject: workspace.projectPath(for: $0)).id == profileID
        }), !pane.title.isEmpty, pane.title != "👻" {
            return pane.title
        }
        if let info = workspace.resources.sessionHistory.historyByID[id],
           profiles.profile(forProject: info.normalizedProjectPath).id == profileID {
            let label = info.label
            if !label.isEmpty { return label }
        }
        return "Session \(id.prefix(8))"
    }

    private func toggle(_ set: inout Set<String>, _ id: String) {
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
    }

    private func setHistory(_ on: Bool) {
        history = on
    }

    private func mutateDismissals(_ change: (inout PCodeActivityDismissals) -> Void) {
        var next = dismissals
        change(&next)
        next.prune(before: Date().addingTimeInterval(-PCodeProjectActivity.Policy.standard.historyWindow))
        dismissals = next
        if !project.isEmpty { next.save(profileID: profileID, project: project) }
    }

    private func openOwner(_ id: String) {
        // Ledger IDs are exact, not selectors. Never fall back to a prefix in another profile.
        let profiles = PCodeProfileStore.shared
        if let pane = workspace.panes.first(where: {
            $0.sessionID == id && profiles.profile(forProject: workspace.projectPath(for: $0)).id == profileID
        }) {
            workspace.select(pane)
        } else if let saved = workspace.resources.sessionHistory.allHistory.first(where: {
            $0.id == id && profiles.profile(forProject: $0.normalizedProjectPath).id == profileID
        }) {
            _ = workspace.open(saved, select: true)
        } else {
            workspace.conductorPane?.composer.showToast("Session unavailable in this profile.")
        }
    }

    private func links(_ item: PCodeCoordinationItem) -> String {
        var parts = [item.key]
        let batch = item.kind == .resource ? item.workerBatch : item.batch
        let worker = item.kind == .resource ? (item.isDelegatedWorker ? item.session : "") : item.executor
        if !batch.isEmpty { parts.append("Batch \(batch)") }
        if !worker.isEmpty { parts.append("Worker \(worker)") }
        if !item.job.isEmpty { parts.append("Job \(item.job)") }
        return parts.joined(separator: " · ")
    }
}
