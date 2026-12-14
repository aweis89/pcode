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
        let sidebar = await reader.snapshot(path: alias.path, profileID: profile, detail: false, watching: [])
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
        let detail = await reader.snapshot(path: alias.path, profileID: profile, detail: true, watching: [])
        #expect(detail.map(\.key) == ["r", "lease", "done", "past"])
        let done = try #require(detail.first { $0.key == "done" })
        #expect(done.evidence == "All passed")
        #expect(done.timing(now: .distantFuture) == "Wait 10s · Run 20s")
        let other = await reader.snapshot(path: alias.path, profileID: UUID(), detail: true, watching: [])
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
        let detail = await reader.snapshot(path: path, profileID: profile, detail: true, watching: [])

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
        let detail = await reader.snapshot(path: path, profileID: profile, detail: true, watching: [])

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
        #expect(ledger.recent(project: "/project").isEmpty)
        #expect(ledger.requests(project: "/project", matchingExecutors: ["exec"]).isEmpty)
        let after = try Data(contentsOf: URL(fileURLWithPath: ledger.requestsPath))
        #expect(original == after)
        #expect(!fm.fileExists(atPath: ledger.resourcesPath))
    }
}
