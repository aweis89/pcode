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

    func timing(now: Date) -> String {
        switch kind {
        case .resource:
            let end = finished ?? (active ? now : nil)
            var parts: [String] = []
            if let created, let until = started ?? end {
                parts.append("Wait \(PCodePeekToolCall.formatDuration(max(0, until.timeIntervalSince(created))))")
            }
            if let started, let end {
                parts.append("Run \(PCodePeekToolCall.formatDuration(max(0, end.timeIntervalSince(started))))")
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
            if let runStart, let runEnd {
                parts.append("Run \(PCodePeekToolCall.formatDuration(max(0, runEnd.timeIntervalSince(runStart))))")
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
        let allRequests = items.filter { $0.kind == .request } + extraRequests.filter { $0.kind == .request }
        let allResources = items.filter { $0.kind == .resource } + extraResources.filter { $0.kind == .resource }
        return items.map { item in
            var copy = item
            switch item.kind {
            case .resource:
                let matching = allRequests.filter { matches(request: $0, resource: item) }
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
                if let job = allResources.first(where: { matches(request: item, resource: $0) }) {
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

    func recent(project: String) -> [Item] {
        let rows = read(.resource, recentFor: project) + read(.request, recentFor: project)
        let top = Array(rows.sorted {
            ($0.finished ?? $0.created ?? .distantPast) > ($1.finished ?? $1.created ?? .distantPast)
        }.prefix(10))
        return Item.link(top)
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

    private func read(_ kind: Item.Kind, recentFor project: String? = nil) -> [Item] {
        let resource = kind == .resource
        var sql = resource ? "SELECT * FROM resource_jobs WHERE profile_id = ? COLLATE NOCASE AND "
                           : "SELECT * FROM requests WHERE "
        var parameters = resource ? [profileID.uuidString] : []
        if let project {
            parameters.append(project)
            sql += "workspace = ? AND status IN ('succeeded','failed','cancelled')"
            sql += " ORDER BY COALESCE(NULLIF(finished_at,''),created_at) DESC LIMIT 10"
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
    private var cache: [UUID: (until: Date, rows: [Item])] = [:]
    private let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    func snapshot(path: String, profileID: UUID, detail: Bool, watching: Set<String>) -> [Item] {
        let ledger = PCodeCoordinationLedger(profileID: profileID, environment: environment)
        let all: [Item]
        if let entry = cache[profileID], entry.until > Date() {
            all = entry.rows
        } else {
            all = ledger.active()
            cache[profileID] = (Date().addingTimeInterval(2.9), all)
        }
        guard detail || !all.isEmpty || !watching.isEmpty else { return [] }
        let project = PCodeFolderTrust.shared.resolveScope(for: path).path
        let active = all.filter { $0.project == project }
        guard detail || !watching.isSubset(of: active.map(\.id)) else { return active }
        let recent = ledger.recent(project: project)
        // A runner can finish between the cached snapshot and this read.
        let closed = Set(recent.map(\.id))
        let combined = active.filter { !closed.contains($0.id) } + recent
        guard detail else { return Item.link(combined) }
        let requestsInCombined = combined.filter { $0.kind == .request }
        let resourcesInCombined = combined.filter { $0.kind == .resource }
        let unmatchedResourceSessions = resourcesInCombined.compactMap { job -> String? in
            guard !job.session.isEmpty,
                  !requestsInCombined.contains(where: { Item.matches(request: $0, resource: job) })
            else { return nil }
            return job.session
        }
        let unmatchedRequestExecutors = requestsInCombined.compactMap { req -> String? in
            guard !req.executor.isEmpty,
                  !resourcesInCombined.contains(where: { Item.matches(request: req, resource: $0) })
            else { return nil }
            return req.executor
        }
        let extraRequests = ledger.requests(project: project, matchingExecutors: unmatchedResourceSessions)
        let extraResources = ledger.resources(project: project, matchingSessions: unmatchedRequestExecutors)
        return Item.link(combined, extraRequests: extraRequests, extraResources: extraResources)
    }
}

struct PCodeCoordinationView: View {
    @ObservedObject var workspace: PCodeWorkspace
    let path: String
    let profileID: UUID
    let detail: Bool
    @State private var items: [PCodeCoordinationItem] = []

    var body: some View {
        let active = items.filter(\.active)
        VStack(alignment: .leading, spacing: 0) {
            if detail && !items.isEmpty {
                disclosure(active: active)
            } else if !detail && !active.isEmpty {
                Button {
                    workspace.openConductor(forProject: path)
                    workspace.expandedCoordinationPath = path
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
        .task {
            while !Task.isCancelled {
                let selected = workspace.selectedPane?.sessionID
                let watching = Set(items.filter {
                    !detail && $0.kind == .request && $0.active && $0.session == selected
                }.map(\.id))
                let next = await PCodeCoordinationReader.shared.snapshot(
                    path: path, profileID: profileID, detail: detail, watching: watching
                )
                guard !Task.isCancelled else { return }
                if let result = next.first(where: { !$0.active && watching.contains($0.id) }),
                   workspace.selectedPane?.sessionID == result.session {
                    workspace.selectedPane?.composer?.showToast("Request \(result.key.prefix(8)) \(result.status)")
                }
                let visible = detail ? next : next.filter(\.active)
                if items != visible { items = visible }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    @ViewBuilder
    private func disclosure(active: [PCodeCoordinationItem]) -> some View {
        let expanded = workspace.expandedCoordinationPath == path
        Button {
            workspace.expandedCoordinationPath = expanded ? nil : path
        } label: {
            HStack {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                Text("Project activity").fontWeight(.medium)
                Spacer()
                Text(active.isEmpty ? "Recent results" : PCodeCoordinationItem.summary(active))
            }
            .padding(.horizontal, 12).frame(height: 26).contentShape(Rectangle())
        }.buttonStyle(.plain)
        if expanded {
            TimelineView(.animation(minimumInterval: 1, paused: active.isEmpty)) { tick in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(items) { item in
                            Divider()
                            record(item, now: tick.date)
                        }
                    }.padding(.horizontal, 12).padding(.bottom, 8)
                }
            }.frame(maxHeight: 220)
        }
        Divider()
    }

    private func openOwner(_ id: String) {
        // Ledger IDs are exact, not selectors. Never fall back to a prefix in another profile.
        let profiles = PCodeProfileStore.shared
        if let pane = workspace.panes.first(where: {
            $0.sessionID == id && profiles.profile(forProject: workspace.projectPath(for: $0)).id == profileID
        }) {
            workspace.select(pane)
        } else if let saved = workspace.allHistory.first(where: {
            $0.id == id && profiles.profile(forProject: $0.normalizedProjectPath).id == profileID
        }) {
            _ = workspace.open(saved, select: true)
        } else {
            workspace.conductorPane?.composer?.showToast("Session unavailable in this profile.")
        }
    }

    private func record(_ item: PCodeCoordinationItem, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.roleLabel)
                if !item.target.isEmpty { Text(item.target).lineLimit(1).help(item.target) }
                Spacer()
                Text(item.displayStatus)
                    .foregroundStyle(item.status == "failed" ? Color.red : Color.primary)
            }.fontWeight(.medium)
            if !item.purpose.isEmpty { Text(item.purpose).foregroundStyle(.primary) }
            HStack {
                if let owner = item.ownerSessionLink {
                    Button("\(item.kind == .request ? "Requester" : "Session") \(owner.prefix(8))") {
                        openOwner(owner)
                    }.buttonStyle(.link).help(owner)
                } else if item.kind == .resource, !item.session.isEmpty {
                    Text("Worker \(item.session.prefix(8))").help(item.session)
                }
                Spacer()
                Text(item.timing(now: now)).monospacedDigit()
            }
            if item.kind == .resource, !item.linkedRequesterSessions.isEmpty {
                HStack(spacing: 6) {
                    Text(item.linkedRequesterSessions.count == 1 ? "Requester" : "Requesters")
                    ForEach(item.linkedRequesterSessions, id: \.self) { sid in
                        Button(String(sid.prefix(8))) {
                            openOwner(sid)
                        }.buttonStyle(.link).help(sid)
                    }
                }
            }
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
        }.fixedSize(horizontal: false, vertical: true)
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
