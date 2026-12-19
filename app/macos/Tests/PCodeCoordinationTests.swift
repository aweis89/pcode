import Foundation
import SQLite3
import Testing
@testable import Ghostty

struct PCodeCoordinationTests {
    private func seed(_ path: String, _ sql: String) throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func idleFoldersShareOneLedgerInvalidationIncludingWALAndBackstop() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let environment = ["XDG_STATE_HOME": root.path]
        let reader = PCodeCoordinationReader(environment: environment)
        let profile = UUID()
        let ledger = PCodeCoordinationLedger(profileID: profile, environment: environment)
        let streams = [await reader.changes(profileID: profile), await reader.changes(profileID: profile)]
        let now = Date()
        var invalidations = 0
        for tick in 1...9 {
            if await reader.check(profile, now: now.addingTimeInterval(Double(3 * tick))) { invalidations += 1 }
        }
        #expect(invalidations == 0)
        let wal = URL(fileURLWithPath: ledger.requestsPath + "-wal")
        try fm.createDirectory(at: wal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: wal)
        #expect(await reader.check(profile, now: now))
        #expect(await !reader.check(profile, now: now))
        #expect(await reader.check(profile, now: now.addingTimeInterval(31)))
        withExtendedLifetime(streams) {}
    }

    @Test func scopeOwnershipAndRecentResults() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let env = ["XDG_STATE_HOME": root.path]
        let profile = UUID()
        let ledger = PCodeCoordinationLedger(profileID: profile, environment: env)
        let project = root.appendingPathComponent("project")
        let alias = root.appendingPathComponent("alias")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let path = PCodeFolderTrust.shared.resolvePath(project.path)
        let pid = profile.uuidString.lowercased()
        #expect(ledger.requestsPath.hasSuffix("/pcode/conductor/profiles/\(pid)/coordination.sqlite3"))
        #expect(ledger.resourcesPath.hasSuffix("/pcode/resources.sqlite3"))
        try seed(ledger.resourcesPath, """
            CREATE TABLE resource_jobs(id, workspace, resource, profile_id, session_id, job_id, purpose,
                status, created_at, started_at, finished_at);
            INSERT INTO resource_jobs VALUES
                ('lease','\(path)','build','\(pid)','worker','j3','Compile','running',
                    '2026-01-01T10:00:00.123456+00:00','2026-01-01T10:00:10.123456+00:00',NULL),
                ('other','\(path)','build','\(UUID())','other','j3','','waiting',NULL,NULL,NULL),
                ('neighbor','\(path)-2','build','\(pid)','other','j3','','waiting',NULL,NULL,NULL),
                ('past','\(path)','build','\(pid)','worker','j1','','failed',NULL,NULL,'2026-01-01T07:00:00Z');
            """)
        try seed(ledger.requestsPath, """
            CREATE TABLE requests(id, workspace, session_id, origin, outcome, target, status, batch_id,
                executor_id, job_id, created_at, claimed_at, started_at, released_at, finished_at, evidence);
            INSERT INTO requests VALUES
                ('r','\(path)','asker','worktree','Check','build','active','b','worker','j3',
                    '2026-01-01T09:59:00Z','2026-01-01T09:59:10Z','2026-01-01T10:00:00Z','','',''),
                ('done','\(path)','asker','','Check','build','succeeded','a','worker','j2',
                    '2026-01-01T08:00:00Z','','2026-01-01T08:00:10Z','','2026-01-01T08:00:30Z','All passed');
            """)
        let reader = PCodeCoordinationReader(environment: env)
        let now = try Date.ISO8601FormatStyle().parse("2026-01-01T10:01:00Z")
        let sidebar = await reader.snapshot(path: alias.path, profileID: profile, detail: false, watching: [], now: now)
        #expect(sidebar.map(\.key) == ["r", "lease"])
        #expect(PCodeCoordinationItem.activeUnits(sidebar).count == 1)
        #expect(PCodeCoordinationItem.summary(sidebar) == "Running · build")
        let request = try #require(sidebar.first)
        let lease = try #require(sidebar.last)
        #expect(request.session == "asker" && request.ownerSessionLink == "asker")
        #expect(request.executor == lease.session && request.job == lease.job)
        #expect(request.batch == "b" && request.origin == "worktree" && request.claimed != nil)
        #expect(lease.isDelegatedWorker && lease.roleLabel == "Worker")
        #expect(lease.ownerSessionLink == nil)
        #expect(lease.linkedRequesterSessions == ["asker"])
        #expect(lease.workerBatch == "b")
        let start = try #require(lease.started)
        #expect(lease.timing(now: start.addingTimeInterval(20)) == "Wait 10s · Run 20s")
        let detail = await reader.snapshot(path: alias.path, profileID: profile, detail: true, watching: [], now: now)
        #expect(detail.map(\.key) == ["r", "lease", "done", "past"])
        // Closed rows older than the read window are not loaded; active rows always are.
        let later = now.addingTimeInterval(2 * 86400)
        let aged = await reader.snapshot(path: alias.path, profileID: profile, detail: true, watching: [], now: later)
        #expect(aged.map(\.key) == ["r", "lease"])
        let older = await reader.snapshot(
            path: alias.path, profileID: profile, detail: true, watching: [], history: true, now: later
        )
        #expect(older.map(\.key) == ["r", "lease", "done", "past"])
        let done = try #require(detail.first { $0.key == "done" })
        #expect(done.evidence == "All passed")
        #expect(done.timing(now: .distantFuture) == "Wait 10s · Run 20s")
        let other = await reader.snapshot(path: alias.path, profileID: UUID(), detail: true, watching: [], now: now)
        #expect(other.isEmpty)
    }

    @Test func batchDeduplicationWorkerVsJobAndWaitingOnResource() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let env = ["XDG_STATE_HOME": root.path]
        let profile = UUID()
        let ledger = PCodeCoordinationLedger(profileID: profile, environment: env)
        let project = root.appendingPathComponent("repo")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let path = PCodeFolderTrust.shared.resolvePath(project.path)
        let pid = profile.uuidString.lowercased()

        let execHex = "0123456789abcdef0123456789abcdef"
        let orphanExecHex = "fedcba9876543210fedcba9876543210"
        let requesterA = "11111111-1111-4111-8111-111111111111"
        let requesterB = "22222222-2222-4222-8222-222222222222"
        let standaloneSession = "33333333-3333-4333-8333-333333333333"

        try seed(ledger.resourcesPath, """
            CREATE TABLE resource_jobs(id, workspace, resource, profile_id, session_id, job_id, purpose,
                status, created_at, started_at, finished_at);
            INSERT INTO resource_jobs VALUES
                ('standalone','\(path)','app-build','\(pid)','\(standaloneSession)','j1','Local build','running',
                    '2026-01-01T10:00:00Z','2026-01-01T10:00:02Z',NULL),
                ('worker-job','\(path)','app-build','\(pid)','\(execHex)','j1','Install app','waiting',
                    '2026-01-01T10:00:10Z',NULL,NULL),
                ('orphan-worker','\(path)','deploy','\(pid)','\(orphanExecHex)','j2','Stale worker','succeeded',
                    '2026-01-01T09:00:00Z','2026-01-01T09:00:05Z','2026-01-01T09:00:25Z');
            """)
        try seed(ledger.requestsPath, """
            CREATE TABLE requests(id, workspace, session_id, origin, outcome, target, status, batch_id,
                executor_id, job_id, created_at, claimed_at, started_at, released_at, finished_at, evidence);
            INSERT INTO requests VALUES
                ('r1','\(path)','\(requesterA)','\(path)','Build app','app-build','active','batch-1','\(execHex)','j1',
                    '2026-01-01T10:00:00Z','2026-01-01T10:00:05Z','2026-01-01T10:00:10Z','','',''),
                ('r2','\(path)','\(requesterB)','\(path)','Build app','app-build','active','batch-1','\(execHex)','j1',
                    '2026-01-01T10:00:02Z','2026-01-01T10:00:05Z','2026-01-01T10:00:10Z','','','');
            """)

        let reader = PCodeCoordinationReader(environment: env)
        let readAt = try Date.ISO8601FormatStyle().parse("2026-01-01T10:01:00Z")
        let detail = await reader.snapshot(path: path, profileID: profile, detail: true, watching: [], now: readAt)

        let workerJob = try #require(detail.first { $0.key == "worker-job" })
        let standaloneJob = try #require(detail.first { $0.key == "standalone" })
        let orphanWorker = try #require(detail.first { $0.key == "orphan-worker" })
        let r1 = try #require(detail.first { $0.key == "r1" })
        let r2 = try #require(detail.first { $0.key == "r2" })

        // Worker vs standalone job ownership & requester links (never link nonexistent executor UUID).
        #expect(workerJob.roleLabel == "Worker")
        #expect(workerJob.ownerSessionLink == nil)
        #expect(workerJob.linkedRequesterSessions == [requesterA, requesterB])
        #expect(workerJob.workerBatch == "batch-1")
        #expect(workerJob.displayStatus == "waiting on resource")

        #expect(standaloneJob.roleLabel == "Job")
        #expect(standaloneJob.ownerSessionLink == standaloneSession)
        #expect(standaloneJob.linkedRequesterSessions.isEmpty)
        #expect(standaloneJob.workerBatch.isEmpty)
        #expect(standaloneJob.displayStatus == "running")

        #expect(orphanWorker.roleLabel == "Worker")
        #expect(orphanWorker.ownerSessionLink == nil)
        #expect(orphanWorker.linkedRequesterSessions.isEmpty)

        // Truthful waiting-on-resource status and no fake Run duration while waiting for lease.
        #expect(r1.waiting && r1.waitingOnResource)
        #expect(r1.displayStatus == "waiting on resource")
        #expect(r2.waiting && r2.waitingOnResource)
        let now = try #require(Date.ISO8601FormatStyle().parse("2026-01-01T10:00:40Z") as Date?)
        #expect(r1.timing(now: now) == "Wait 40s")

        // Sidebar counts 1 unit for the waiting batch + worker job, plus 1 unit for standalone job.
        let activeOnly = detail.filter(\.active)
        #expect(PCodeCoordinationItem.activeUnits(activeOnly).count == 2)
        #expect(PCodeCoordinationItem.summary(activeOnly) == "1 active · 1 waiting")

        // Without the standalone job, the shared batch + its waiting worker job collapse to 1 waiting unit.
        let batchOnly = [r1, r2, workerJob]
        #expect(PCodeCoordinationItem.activeUnits(batchOnly).count == 1)
        #expect(PCodeCoordinationItem.summary(batchOnly) == "Waiting on app-build")
    }

    @Test func postReleaseVerificationDoesNotCountAsRunTime() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let env = ["XDG_STATE_HOME": root.path]
        let profile = UUID()
        let ledger = PCodeCoordinationLedger(profileID: profile, environment: env)
        let project = root.appendingPathComponent("repo")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let path = PCodeFolderTrust.shared.resolvePath(project.path)
        let pid = profile.uuidString.lowercased()

        let execVerifying = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let execCancelled = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let requester = "44444444-4444-4444-8444-444444444444"

        try seed(ledger.resourcesPath, """
            CREATE TABLE resource_jobs(id, workspace, resource, profile_id, session_id, job_id, purpose,
                status, created_at, started_at, finished_at);
            INSERT INTO resource_jobs VALUES
                ('job-done','\(path)','app-build','\(pid)','\(execVerifying)','j1','Build','succeeded',
                    '2026-01-01T10:00:10Z','2026-01-01T10:00:15Z','2026-01-01T10:00:35Z'),
                ('job-cancelled','\(path)','app-build','\(pid)','\(execCancelled)','j1','Queued','cancelled',
                    '2026-01-01T08:00:05Z',NULL,'2026-01-01T08:00:20Z');
            """)
        try seed(ledger.requestsPath, """
            CREATE TABLE requests(id, workspace, session_id, origin, outcome, target, status, batch_id,
                executor_id, job_id, created_at, claimed_at, started_at, released_at, finished_at, evidence);
            INSERT INTO requests VALUES
                ('verifying','\(path)','\(requester)','\(path)','Install','app-build','active','b-verify',
                    '\(execVerifying)','j1',
                    '2026-01-01T10:00:00Z','2026-01-01T10:00:05Z','2026-01-01T10:00:10Z','2026-01-01T10:00:35Z','',''),
                ('finished-after-verify','\(path)','\(requester)','\(path)','Deploy','','succeeded','b-done',
                    'cccccccccccccccccccccccccccccccc','j1',
                    '2026-01-01T09:00:00Z','2026-01-01T09:00:05Z','2026-01-01T09:00:10Z',
                    '2026-01-01T09:00:30Z','2026-01-01T09:01:15Z','Rollout healthy'),
                ('cancelled-waiting','\(path)','\(requester)','\(path)','Install','app-build','cancelled','b-cancel',
                    '\(execCancelled)','j1',
                    '2026-01-01T08:00:00Z','2026-01-01T08:00:02Z','2026-01-01T08:00:05Z',
                    '2026-01-01T08:00:20Z','2026-01-01T08:00:20Z','');
            """)

        let reader = PCodeCoordinationReader(environment: env)
        let now = try Date.ISO8601FormatStyle().parse("2026-01-01T10:01:00Z")
        let detail = await reader.snapshot(path: path, profileID: profile, detail: true, watching: [], now: now)

        let verifying = try #require(detail.first { $0.key == "verifying" })
        #expect(verifying.isVerifying)
        #expect(verifying.displayStatus == "verifying")
        #expect(!verifying.waiting)
        #expect(verifying.latestMilestone?.label == "Released")
        #expect(PCodeCoordinationItem.summary([verifying]) == "Verifying · app-build")
        let later = try Date.ISO8601FormatStyle().parse("2026-01-01T10:01:20Z")
        // Run stays frozen at 20s (10:00:15 -> 10:00:35); 45s post-release verification is separate.
        #expect(verifying.timing(now: later) == "Wait 15s · Run 20s · Verify 45s")

        let finished = try #require(detail.first { $0.key == "finished-after-verify" })
        // Even with no resource_jobs row, Run stops at released_at (20s), not finished_at (65s).
        #expect(finished.timing(now: .distantFuture) == "Wait 10s · Run 20s · Verify 45s")

        let cancelled = try #require(detail.first { $0.key == "cancelled-waiting" })
        // Cancelled while waiting on the resource lease: never ran, no verification duration.
        #expect(cancelled.timing(now: .distantFuture) == "Wait 20s")
        #expect(cancelled.runDuration() == nil)
    }

    @Test func absentAndLegacyDatabasesAreNotCreatedOrMigrated() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let ledger = PCodeCoordinationLedger(profileID: PCodeProfile.defaultID, environment: ["XDG_STATE_HOME": root.path])
        #expect(ledger.active().isEmpty)
        #expect(!fm.fileExists(atPath: root.path))
        try seed(ledger.requestsPath, """
            CREATE TABLE requests(id, workspace, session_id, status);
            INSERT INTO requests VALUES ('r','/project','owner','pending');
            """)
        let original = try Data(contentsOf: URL(fileURLWithPath: ledger.requestsPath))
        let pending = try #require(ledger.active().first)
        #expect(pending.waiting && pending.executor.isEmpty && pending.started == nil && pending.released == nil)
        #expect(pending.displayStatus == "pending")
        #expect(ledger.recent(project: "/project", since: .distantPast).isEmpty)
        #expect(ledger.requests(project: "/project", matchingExecutors: ["exec"]).isEmpty)
        let after = try Data(contentsOf: URL(fileURLWithPath: ledger.requestsPath))
        #expect(original == after)
        #expect(!fm.fileExists(atPath: ledger.resourcesPath))
    }
}

// MARK: - Project activity grouping, supersession, age-out and dismissal

extension PCodeCoordinationTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(
        _ key: String, session: String, status: String, purpose: String = "Run focused tests",
        target: String = "app-build", minutesAgo: Double
    ) -> PCodeCoordinationItem {
        let finished = Self.now.addingTimeInterval(-minutesAgo * 60)
        let active = status == "running" || status == "waiting"
        return PCodeCoordinationItem(
            kind: .resource, key: key, project: "/p", session: session, status: status, target: target,
            purpose: purpose, job: "j\(key)", executor: "", batch: "", origin: "", evidence: "",
            observedRevision: "", inclusion: "", created: finished.addingTimeInterval(-60), claimed: nil,
            started: finished.addingTimeInterval(-50), released: nil, finished: active ? nil : finished
        )
    }

    private var busy: String { "aaaaaaaa-0000-4000-8000-000000000001" }
    private var other: String { "bbbbbbbb-0000-4000-8000-000000000002" }
    private var third: String { "cccccccc-0000-4000-8000-000000000003" }

    @Test func failuresFollowedByAPassAreFoldedNotFlagged() throws {
        let items = [
            job("1", session: busy, status: "failed", minutesAgo: 50),
            job("2", session: busy, status: "failed", minutesAgo: 40),
            job("3", session: busy, status: "succeeded", minutesAgo: 30),
            job("4", session: busy, status: "failed", minutesAgo: 20),
            job("5", session: busy, status: "succeeded", minutesAgo: 10),
        ]
        let activity = PCodeProjectActivity.build(items, now: Self.now)
        #expect(activity.groups.count == 1)
        let group = try #require(activity.groups.first)
        #expect(group.runs.map(\.item.key) == ["5", "4", "3", "2", "1"])
        #expect(group.runs.map(\.state) == [.passed, .fixedLater, .passed, .fixedLater, .fixedLater])
        #expect(group.unresolved.isEmpty)
        #expect(activity.unresolvedFailures == 0)
        #expect(group.summary == "5 runs · passed after 3 failed attempts")
        #expect(activity.headline == "1 session · all passed")
    }

    @Test func latestFailureInALaneStaysUnresolved() throws {
        let items = [
            job("1", session: busy, status: "succeeded", minutesAgo: 50),
            job("2", session: busy, status: "failed", minutesAgo: 30),
            job("3", session: busy, status: "failed", minutesAgo: 20),
            // A passing test run doesn't settle a failed install.
            job("4", session: other, status: "failed", purpose: "Install the app from master", minutesAgo: 15),
            job("5", session: other, status: "succeeded", purpose: "Run focused tests", minutesAgo: 5),
        ]
        let activity = PCodeProjectActivity.build(items, now: Self.now)
        let busyGroup = try #require(activity.groups.first { $0.id == busy })
        #expect(busyGroup.runs.map(\.state) == [.failed, .retried, .passed])
        #expect(busyGroup.unresolved.map(\.item.key) == ["3"])
        let otherGroup = try #require(activity.groups.first { $0.id == other })
        #expect(otherGroup.unresolved.map(\.item.key) == ["4"])
        #expect(otherGroup.runs.first { $0.item.key == "4" }?.kind == .install)
        #expect(activity.unresolvedFailures == 2)
        #expect(activity.headline == "2 failing")
        #expect(activity.neutralHeadline.isEmpty && activity.failingHeadline == "2 failing")
        // Groups with something failing sort above quieter ones regardless of age.
        let mixed = PCodeProjectActivity.build(
            items + [job("6", session: third, status: "succeeded", minutesAgo: 1)], now: Self.now
        )
        #expect(mixed.groups.last?.id == third)
    }

    @Test func resultsAgeOutButUnresolvedFailuresLinger() {
        let items = [
            job("ok", session: busy, status: "succeeded", minutesAgo: 90),
            job("bad", session: other, status: "failed", minutesAgo: 5 * 60),
            // An aged-out success in the same session does not hitch a ride on a recent run or lingering failure.
            job("old-pass", session: other, status: "succeeded", minutesAgo: 6 * 60),
            // A failure superseded by a later pass ages out with routine results, not after a day.
            job("fixed-old", session: busy, status: "failed", minutesAgo: 120),
            job("stale", session: third, status: "failed", minutesAgo: 25 * 60),
        ]
        let activity = PCodeProjectActivity.build(items, now: Self.now)
        #expect(activity.groups.map(\.id) == [other])
        #expect(activity.groups[0].runs.map(\.item.key) == ["bad"])
        #expect(activity.hiddenRuns == 4)
        #expect(activity.headline == "1 failing")

        let quiet = PCodeProjectActivity.build([items[0]], now: Self.now)
        #expect(quiet.groups.isEmpty && quiet.active.isEmpty)
        #expect(quiet.hiddenRuns == 1)
        #expect(quiet.headline == "Nothing recent")
        #expect(PCodeProjectActivity.build([], now: Self.now).headline.isEmpty)

        let history = PCodeProjectActivity.build(items, now: Self.now, history: true)
        #expect(Set(history.groups.map(\.id)) == [busy, other, third])
        #expect(history.showingHistory)
    }

    @Test func dismissalHidesClosedRunsButNeverActiveWork() {
        let running = job("live", session: busy, status: "running", minutesAgo: 0)
        let items = [
            running,
            job("1", session: busy, status: "failed", minutesAgo: 10),
            job("2", session: other, status: "succeeded", minutesAgo: 5),
        ]
        var cleared = PCodeActivityDismissals()
        cleared.clearAll(at: Self.now)
        let afterClear = PCodeProjectActivity.build(items, now: Self.now, dismissals: cleared)
        #expect(afterClear.groups.isEmpty)
        #expect(afterClear.active.map(\.key) == ["live"])
        #expect(afterClear.headline == "Running · app-build")
        // "Show older" still reaches cleared runs.
        #expect(PCodeProjectActivity.build(items, now: Self.now, dismissals: cleared, history: true).groups.count == 2)

        var one = PCodeActivityDismissals()
        one.dismiss(group: other, at: Self.now.addingTimeInterval(-5 * 60))
        let afterDismiss = PCodeProjectActivity.build(items, now: Self.now, dismissals: one)
        #expect(afterDismiss.groups.map(\.id) == [busy])
        // The dismissed session's next run comes back on its own.
        let next = items + [job("3", session: other, status: "succeeded", minutesAgo: 1)]
        let returned = PCodeProjectActivity.build(next, now: Self.now, dismissals: one)
        #expect(returned.groups.first { $0.id == other }?.runs.map(\.item.key) == ["3"])

        // Dismissals round-trip per profile and project without touching the ledger.
        let defaults = UserDefaults(suiteName: "pcode.tests.\(UUID().uuidString)")!
        let profile = UUID()
        one.save(profileID: profile, project: "/p", defaults: defaults)
        #expect(PCodeActivityDismissals.load(profileID: profile, project: "/p", defaults: defaults) == one)
        #expect(PCodeActivityDismissals.load(profileID: UUID(), project: "/p", defaults: defaults) == PCodeActivityDismissals())
        #expect(PCodeActivityDismissals.load(profileID: profile, project: "/q", defaults: defaults) == PCodeActivityDismissals())

        // Monotonic cutoffs and pruning clear expired clearedBefore and group entries.
        var monotonic = PCodeActivityDismissals()
        let future = Self.now.addingTimeInterval(60)
        monotonic.dismiss(group: other, at: future)
        monotonic.clearAll(at: Self.now)
        #expect(monotonic.clearedBefore == Self.now)
        #expect(monotonic.groups[other] == future)
        monotonic.prune(before: future.addingTimeInterval(1))
        #expect(monotonic == PCodeActivityDismissals())
        monotonic.save(profileID: profile, project: "/p", defaults: defaults)
        #expect(defaults.object(forKey: PCodeActivityDismissals.key(profileID: profile, project: "/p")) == nil)
    }

    @Test func oneBusySessionTakesOneRowAndDoesNotCrowdOutOthers() {
        var items = (0..<17).map { i in
            job("b\(i)", session: busy, status: i % 4 == 1 ? "failed" : "succeeded", minutesAgo: Double(i * 2))
        }
        items.append(job("install", session: other, status: "succeeded", purpose: "Build and install from master", minutesAgo: 40))
        items.append(job("install2", session: third, status: "succeeded", purpose: "Install reviewed build", minutesAgo: 55))
        let activity = PCodeProjectActivity.build(items, now: Self.now)
        #expect(activity.groups.map(\.id) == [busy, other, third])
        #expect(activity.groups[0].runs.count == 17)
        #expect(activity.groups[0].unresolved.isEmpty)
        #expect(activity.groups[1].latest.kind == .install)

        var policy = PCodeProjectActivity.Policy.standard
        policy.maxGroups = 2
        let capped = PCodeProjectActivity.build(items, now: Self.now, policy: policy)
        #expect(capped.groups.map(\.id) == [busy, other])
        #expect(capped.hiddenRuns == 1)
    }

    @Test func workerJobsFoldIntoTheirRequest() throws {
        let executor = "0123456789abcdef0123456789abcdef"
        let activeExec = "1123456789abcdef0123456789abcdef"
        let finished = Self.now.addingTimeInterval(-300)
        let request = PCodeCoordinationItem(
            kind: .request, key: "req", project: "/p", session: busy, status: "succeeded", target: "app-build",
            purpose: "Install from master", job: "j1", executor: executor, batch: "b", origin: "", evidence: "ok",
            observedRevision: "", inclusion: "", created: finished.addingTimeInterval(-120), claimed: nil,
            started: finished.addingTimeInterval(-100), released: finished, finished: finished
        )
        let worker = PCodeCoordinationItem(
            kind: .resource, key: "w", project: "/p", session: executor, status: "succeeded", target: "app-build",
            purpose: "Install from master", job: "j1", executor: "", batch: "", origin: "", evidence: "",
            observedRevision: "", inclusion: "", created: finished.addingTimeInterval(-100), claimed: nil,
            started: finished.addingTimeInterval(-90), released: nil, finished: finished
        )
        // Active request hides both an active worker and an already-closed worker while verifying.
        let activeReq = PCodeCoordinationItem(
            kind: .request, key: "live-req", project: "/p", session: other, status: "active", target: "app-build",
            purpose: "Verify rollout", job: "j2", executor: activeExec, batch: "b2", origin: "", evidence: "",
            observedRevision: "", inclusion: "", created: Self.now.addingTimeInterval(-60), claimed: nil,
            started: Self.now.addingTimeInterval(-50), released: nil, finished: nil
        )
        let activeWorker = PCodeCoordinationItem(
            kind: .resource, key: "live-w", project: "/p", session: activeExec, status: "running", target: "app-build",
            purpose: "Verify rollout", job: "j2", executor: "", batch: "", origin: "", evidence: "",
            observedRevision: "", inclusion: "", created: Self.now.addingTimeInterval(-50), claimed: nil,
            started: Self.now.addingTimeInterval(-40), released: nil, finished: nil
        )
        let orphan = job("orphan", session: "fedcba9876543210fedcba9876543210", status: "failed", minutesAgo: 3)
        let activity = PCodeProjectActivity.build(
            PCodeCoordinationItem.link([request, worker, activeReq, activeWorker, orphan]), now: Self.now
        )
        #expect(activity.active.map(\.key) == ["live-req"])
        let requester = try #require(activity.groups.first { $0.id == busy })
        #expect(requester.runs.map(\.item.key) == ["req"])
        #expect(requester.latest.kind == .request)
        let conductor = try #require(activity.groups.first { $0.id == PCodeProjectActivity.conductorGroupID })
        #expect(conductor.session == nil && conductor.runs.map(\.item.key) == ["orphan"])
    }

    @Test func cancelledRunsAreNotReportedAsPassedAndDoNotClearFailures() throws {
        let onlyCancelled = PCodeProjectActivity.build(
            [job("c1", session: busy, status: "cancelled", minutesAgo: 5)], now: Self.now
        )
        #expect(onlyCancelled.headline == "1 session · cancelled")

        let mixedQuiet = PCodeProjectActivity.build([
            job("c1", session: busy, status: "cancelled", minutesAgo: 5),
            job("p1", session: other, status: "succeeded", minutesAgo: 4),
        ], now: Self.now)
        #expect(mixedQuiet.headline == "2 sessions recent")

        let afterFailure = PCodeProjectActivity.build([
            job("f1", session: busy, status: "failed", minutesAgo: 10),
            job("c2", session: busy, status: "cancelled", minutesAgo: 5),
        ], now: Self.now)
        let group = try #require(afterFailure.groups.first)
        #expect(group.runs.map(\.state) == [.cancelled, .failed])
        #expect(group.unresolved.map(\.item.key) == ["f1"])
        #expect(afterFailure.headline == "1 failing")
    }

    @Test func equalTimestampsSortDeterministically() {
        let items = [
            job("r2", session: third, status: "succeeded", minutesAgo: 5),
            job("r1", session: busy, status: "succeeded", minutesAgo: 5),
            job("r3", session: other, status: "succeeded", minutesAgo: 5),
        ]
        let first = PCodeProjectActivity.build(items, now: Self.now).groups.map(\.id)
        let second = PCodeProjectActivity.build(items.reversed(), now: Self.now).groups.map(\.id)
        #expect(first == [busy, other, third])
        #expect(first == second)
    }

    @Test func kindsAreReadFromThePurpose() {
        #expect(PCodeActivityKind.of(job("a", session: busy, status: "succeeded", purpose: "Build and install from master", minutesAgo: 1)) == .install)
        #expect(PCodeActivityKind.of(job("b", session: busy, status: "succeeded", purpose: "Verify wheel forwarding", minutesAgo: 1)) == .test)
        #expect(PCodeActivityKind.of(job("c", session: busy, status: "succeeded", purpose: "Build isolated Pcode for visual review", minutesAgo: 1)) == .build)
        #expect(PCodeActivityKind.of(job("d", session: busy, status: "succeeded", purpose: "", minutesAgo: 1)) == .job)
        // Word boundaries prevent cross-lane misclassification.
        #expect(PCodeActivityKind.of(job("e", session: busy, status: "succeeded", purpose: "Verify installed app", minutesAgo: 1)) == .test)
        #expect(PCodeActivityKind.of(job("f", session: busy, status: "succeeded", purpose: "Test install script", minutesAgo: 1)) == .test)
        #expect(PCodeActivityKind.of(job("g", session: busy, status: "succeeded", purpose: "Build latest release", minutesAgo: 1)) == .build)
        #expect(PCodeActivityKind.of(job("h", session: busy, status: "succeeded", purpose: "Checkout main branch", minutesAgo: 1)) == .job)
    }
}
