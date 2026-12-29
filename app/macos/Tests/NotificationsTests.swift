import AppKit
import Foundation
import SwiftUI
import Testing

@testable import Pcode

struct NotificationsTests {
    /// Questions as toasts and alerts; `AskedQuestionTests` covers the floating panel.
    private static func toastDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(false, forKey: NotificationSettings.questionPanelKey)
        return defaults
    }

    @Test @MainActor func inboxCollectsAcrossProjectsAndNavigatesOnlyOnOpen() {
        let watcher = NotificationWatcher(defaults: Self.toastDefaults())
        var opened: [String] = []
        watcher.onOpenSession = { opened.append($0.sessionID) }
        watcher.postNative = { _ in }
        for id in ["personal", "work"] {
            watcher.deliver(.init(id: id, sessionID: id, kind: "question", message: "Choose",
                                  workspace: "/\(id)"), isAppActive: false)
        }
        let inbox = InboxProjection(history: watcher.history, resolved: [], persisted: [:], queue: [])
        #expect(inbox.requests.map(\.sessionID) == ["work", "personal"])
        #expect(opened.isEmpty && watcher.historyOwner == nil)
        watcher.open(inbox.requests[1])
        #expect(opened == ["personal"])
    }

    @Test func inboxIncludesFirstObservedWaitsWithoutNotificationDelivery() {
        var live = InboxProjection.Live()
        live.observe(id: "focused", title: "Open", workspace: "/repo", activity: .waiting)
        live.observe(id: "", title: "Starting", workspace: "", activity: .waiting)
        for waiting in [false, true] {
            let host = HostStatus(hostID: "h", pid: 1, sessionID: waiting ? "detached" : "busy",
                                       state: "working", title: "Host", outcome: "failed", turns: 1,
                                       unseen: false, updated: 0, waitingForUser: waiting)
            live.observe(host: host, workspace: "/repo")
        }
        let inbox = InboxProjection(history: [], resolved: [], persisted: [:], queue: [], live: live)
        #expect(inbox.count == 2)
        #expect(inbox.requests.map(\.sessionID) == ["detached", "focused"])
        #expect(inbox.requests.allSatisfy { $0.kind == "approval" && $0.workspace == "/repo" })
    }

    @Test func cardNamesTheSessionByTitleNotWorktreeAndID() {
        let event = SessionAttention(
            id: "live:approval:d2a8557e99", sessionID: "d2a8557e99", kind: "approval",
            message: "Waiting for your input.", workspace: "/src/.worktrees/pcode-d2a8557e")
        // Before: "pcode-d2a8557e · d2a8557e".
        #expect(event.cardSource() == "pcode-d2a8557e · d2a8557e")
        #expect(event.cardSource(project: "pcode", sessionTitle: "Investigate rainbow spinner")
            == "pcode · Investigate rainbow spinner")
        // A placeholder title loses to the event's own title, then to the short id.
        #expect(event.cardSource(project: "pcode", sessionTitle: SessionInfo.untitledLabel)
            == "pcode · d2a8557e")
        #expect(event.cardSource(project: "pcode", sessionTitle: "New session") == "pcode · d2a8557e")
        let titled = SessionAttention(
            id: "a", sessionID: "s", kind: "approval", message: "Approve?", workspace: "/repo", title: "Saved title")
        #expect(titled.cardSource(sessionTitle: "") == "repo · Saved title")
        #expect(titled.cardSource(project: "", sessionTitle: "Live title") == "repo · Live title")
        // The event's own placeholder title doesn't beat the short id either.
        let untitled = SessionAttention(
            id: "u", sessionID: "abcdef123456", kind: "approval", message: "Approve?",
            workspace: "/repo", title: SessionInfo.untitledLabel)
        #expect(untitled.cardSource(sessionTitle: SessionInfo.newSessionLabel) == "repo · abcdef12")
    }

    @Test func inboxApprovalsFollowCurrentWaitNotHistory() {
        let approval = SessionAttention(id: "a", sessionID: "s", kind: "approval", message: "Approve?")
        let failure = SessionAttention(id: "f", sessionID: "s", kind: "failed", message: "Earlier failure")
        let question = SessionAttention(id: "q", sessionID: "s", kind: "question", message: "Which?")
        var live = InboxProjection.Live()
        live.observe(id: "s", title: "Open", workspace: "", activity: .waiting)
        let inbox = InboxProjection(history: [failure, approval], resolved: [], persisted: [:], queue: [], live: live)
        #expect(inbox.requests == [approval])
        let explicit = InboxProjection(history: [approval], resolved: [], persisted: ["s": question], queue: [], live: live)
        #expect(explicit.requests == [question])
        let resumed = InboxProjection(history: [approval, question], resolved: ["q"], persisted: [:], queue: [])
        #expect(resumed.requests.isEmpty)
    }

    @Test @MainActor func inboxOnlyAddsCurrentUnacknowledgedPaneFailures() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        session.attachForTesting()
        let pane = SessionPane(composer: session, directory: dir, sessionID: "s")
        let failure = SessionAttention(id: "f", sessionID: "s", kind: "failed", message: "Failed")
        func requests(resolved: Set<String>) -> [SessionAttention] {
            var live = InboxProjection.Live()
            live.observe(id: "s", title: "Focused", workspace: "", activity: pane.activity,
                         unannouncedFailure: pane.hasUnannouncedFailure)
            return InboxProjection(history: [failure], resolved: resolved, persisted: [:], queue: [], live: live).requests
        }
        let start: [String: Any] = ["busy": true, "turn_outcome": ""]
        let fail: [String: Any] = ["busy": false, "turn_outcome": "failed"]
        session.receive("state", [fail], [:]) // Restoring a failed session is not a new failure.
        #expect(requests(resolved: ["f"]).isEmpty)
        session.receive("state", [start], [:])
        session.receive("state", [fail], [:])
        pane.hasUnannouncedFailure = false // The watcher took this turn's alert.
        #expect(requests(resolved: []) == [failure])
        #expect(requests(resolved: ["f"]).isEmpty)

        // A subsequent failure while focused has no alert. The old one can't hide it.
        session.receive("state", [start], [:])
        session.receive("state", [fail], [:])
        #expect(requests(resolved: ["f"]).map(\.id) == ["live:failed:s"])
        #expect(requests(resolved: []).map(\.id) == ["live:failed:s"])
        session.receive("state", [start], [:])
        #expect(!pane.hasUnannouncedFailure)
        session.receive("state", [fail], [:])
        pane.clearLastResponseDate() // /resume changed the session in place.
        #expect(requests(resolved: ["f"]).isEmpty)
    }

    @Test func attentionRoundTripAndClear() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "sess-abc123"
        let dir = root.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload: [String: Any] = [
            "id": "n1",
            "session_id": sid,
            "kind": "question",
            "message": "CI is red on master",
            "question": "Merge anyway or hold?",
            "options": ["Merge anyway", "Hold"],
            "workspace": "/tmp/demo",
            "title": "Fix bug",
            "created_at": "2026-12-04T22:00:00Z",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: dir.appendingPathComponent(SessionAttention.attentionFilename))

        let loaded = SessionAttention.load(sessionID: sid, root: root)
        #expect(loaded?.id == "n1")
        #expect(loaded?.kind == "question")
        #expect(loaded?.label == "Question")
        #expect(loaded?.options == ["Merge anyway", "Hold"])
        #expect(loaded?.summaryLine == "CI is red on master — Merge anyway or hold?")

        let batch = SessionAttention.loadBatch(sessionIDs: [sid, "missing"], root: root)
        #expect(batch.count == 1)
        #expect(batch[sid] == loaded)

        #expect(SessionAttention.clear(sessionID: sid, root: root))
        #expect(SessionAttention.load(sessionID: sid, root: root) == nil)
    }

    @Test func infoKindIsNotPersistedAsActionableAttention() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-info-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sid = "sess-info"
        let dir = root.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = #"{"id":"n2","session_id":"sess-info","kind":"info","message":"Deployed"}"#
        try Data(payload.utf8).write(to: dir.appendingPathComponent(SessionAttention.attentionFilename))

        #expect(SessionAttention.load(sessionID: sid, root: root) == nil)
    }

    @Test func pathTraversalAndSymlinkRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-sym-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        #expect(SessionAttention.attentionURL(sessionID: "../escape", root: root) == nil)
        #expect(SessionAttention.attentionURL(sessionID: "a/b", root: root) == nil)
        #expect(SessionAttention.attentionURL(sessionID: "bad\0id", root: root) == nil)

        let target = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("linked-sess", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(SessionAttention.attentionURL(sessionID: "linked-sess", root: root) == nil)
    }

    @Test func loadBatchTrimsAndRejectsTraversalAndSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-attn-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let payload = #"{"id":"n1","session_id":"sess-ok","kind":"question","message":"Pick one"}"#
        let okDir = root.appendingPathComponent("sess-ok", isDirectory: true)
        try FileManager.default.createDirectory(at: okDir, withIntermediateDirectories: true)
        let okFile = okDir.appendingPathComponent(SessionAttention.attentionFilename)
        try Data(payload.utf8).write(to: okFile)

        // Symlinked session directory pointing to valid session
        let linkedDir = root.appendingPathComponent("linked-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedDir, withDestinationURL: okDir)

        // Real session directory with symlinked attention.json
        let symFileDir = root.appendingPathComponent("sym-file", isDirectory: true)
        try FileManager.default.createDirectory(at: symFileDir, withIntermediateDirectories: true)
        let symFile = symFileDir.appendingPathComponent(SessionAttention.attentionFilename)
        try FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: okFile)

        let batch = SessionAttention.loadBatch(
            sessionIDs: [
                " sess-ok\n",
                "../escape",
                "a/b",
                "bad\0id",
                "linked-dir",
                "sym-file",
                "missing-sess",
            ],
            root: root
        )
        #expect(batch.keys.sorted() == [" sess-ok\n"])
        #expect(batch[" sess-ok\n"]?.message == "Pick one")
    }

    @Test func acknowledgedFailureDoesNotMaskAttention() throws {
        let json = #"{"id":"sess-1","workspace":"/tmp/demo","updated":"2026-12-04T22:00:00Z","turns":2,"status":"failed"}"#
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        let token = SidebarStatus.failureToken(turns: 2, status: "failed")
        let attn = SessionAttention(id: "a1", sessionID: "sess-1", kind: "blocked", message: "No token")
        let resolved = SidebarStatus.resolve(
            info: info,
            acknowledgedToken: token,
            attention: attn
        )
        #expect(resolved.activity == .waiting)
        #expect(resolved.attention == attn)

        // An unacknowledged failure outranks the flag: the row is a failed turn's red dot.
        let failed = SidebarStatus.resolve(info: info, attention: attn)
        #expect(failed.activity == .failed)
        #expect(failed.attention == nil)
    }

    /// The sidebar mark draws a waiting row's flag by kind, so the resolution carries it
    /// only while the row is waiting: a running turn shows the spinner.
    @Test func resolutionCarriesAttentionOnlyWhileWaiting() {
        let attn = SessionAttention(
            id: "a1", sessionID: "sess-1", kind: "incomplete", message: "Could not push")
        #expect(SidebarStatus.resolve(attention: attn).attention == attn)
        // A live prompt with the flag still up keeps the flag's mark.
        #expect(SidebarStatus.resolve(paneActivity: .waiting, attention: attn).attention == attn)
        let running = SidebarStatus.resolve(paneActivity: .running, attention: attn)
        #expect(running.activity == .running)
        #expect(running.attention == nil)
        #expect(SidebarStatus.resolve(paneActivity: .waiting).attention == nil)
    }

    @Test func attentionKindsHaveDistinctMarks() {
        let kinds = ["question", "blocked", "incomplete"]
        let symbols = Set((kinds + [SessionAttention.handover]).map(SessionAttention.symbolName(forKind:)))
        #expect(symbols.count == kinds.count + 1)
        #expect(Set(kinds.map(SessionAttention.tintColor(forKind:))).count == kinds.count)
        let attn = SessionAttention(
            id: "a1", sessionID: "s", kind: "blocked", message: "No token", question: "Add one?")
        #expect(attn.statusHelp == "Blocked: No token — Add one?")
        #expect(NeedsYouReason.attention(kind: "incomplete", message: "").label == "Incomplete")
    }

    @Test func sidebarStatusAndBoardIncludeAttention() {
        let attn = SessionAttention(
            id: "a1",
            sessionID: "sess-1",
            kind: "question",
            message: "Need choice",
            question: "A or B?",
            options: ["A", "B"]
        )
        let resolved = SidebarStatus.resolve(attention: attn)
        #expect(resolved.activity == .waiting)

        let snap = BoardSessionSnapshot(
            sessionID: "sess-1",
            paneID: nil,
            title: "My session",
            activity: .idle,
            failureReason: nil,
            isUnread: false,
            isOpenPane: false,
            isHosted: false,
            worktreeName: nil,
            planCompleted: 0,
            planTotal: 0,
            planHeadline: nil,
            updatedDate: Date(),
            attention: attn
        )
        let columns = TaskBoard.buildColumns(tasks: [], sessions: [snap])
        let inbox = columns[.needsYou] ?? []
        #expect(inbox.count == 1)
        #expect(inbox[0].needsYouReason == .attention(kind: "question", message: "Need choice — A or B?"))
    }

    @Test @MainActor func watcherDeliversForegroundToastAndSuppressesWhenViewing() {
        let defaults = Self.toastDefaults()
        defaults.set(true, forKey: NotificationSettings.infoKey)
        let watcher = NotificationWatcher(directory: FileManager.default.temporaryDirectory, defaults: defaults)
        var opened: SessionAttention?
        watcher.onEvent = { opened = $0 }
        watcher.isViewingSession = { $0 == "viewed-sess" }

        let other = SessionAttention(
            id: "t1",
            sessionID: "other-sess",
            kind: "question",
            message: "Pick a color",
            options: ["Red", "Blue"]
        )
        watcher.deliver(other, isAppActive: true)
        #expect(opened == other)
        #expect(watcher.activeToasts.count == 1)
        #expect(watcher.activeToasts[0].options == ["Red", "Blue"])

        let viewed = SessionAttention(
            id: "t2",
            sessionID: "viewed-sess",
            kind: "blocked",
            message: "Missing key"
        )
        watcher.deliver(viewed, isAppActive: true)
        #expect(opened == viewed)
        #expect(watcher.activeToasts.count == 1) // actionable suppressed because banner is already visible

        // Non-actionable `info` toast still displays on the focused session (no inline banner).
        let viewedInfo = SessionAttention(
            id: "t3",
            sessionID: "viewed-sess",
            kind: "info",
            message: "Deploy finished"
        )
        watcher.deliver(viewedInfo, isAppActive: true)
        #expect(watcher.activeToasts.count == 2)

        // Replacing an existing session's toast keeps a single entry cleanly.
        let replacement = SessionAttention(
            id: "t4",
            sessionID: "other-sess",
            kind: "incomplete",
            message: "Updated notice"
        )
        watcher.deliver(replacement, isAppActive: true)
        #expect(watcher.activeToasts.count == 2)
        #expect(watcher.activeToasts.first?.id == "t4")

        watcher.dismissToast(id: "t4")
        watcher.dismissToast(id: "t3")
        #expect(watcher.activeToasts.isEmpty)
    }

    @Test @MainActor func deliveryModesAndFilters() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: NotificationSettings.questionPanelKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let watcher = NotificationWatcher(defaults: defaults)
        let question = SessionAttention(id: "q", sessionID: "s", kind: "question", message: "Which?")
        let done = SessionAttention(id: "d", sessionID: "s", kind: "completed", message: "Done")
        let info = SessionAttention(id: "i", sessionID: "s", kind: "info", message: "FYI")
        typealias Settings = NotificationSettings
        #expect(watcher.escalationDelay == 60)
        #expect(Settings(defaults: defaults).backgroundOnly)
        defaults.set("always", forKey: "PCodeNotificationMode")
        #expect(!Settings(defaults: defaults).backgroundOnly)
        defaults.set("inAppOnly", forKey: "PCodeNotificationMode")
        #expect(!Settings(defaults: defaults).native)
        defaults.set(true, forKey: Settings.nativeKey)
        #expect(Settings(defaults: defaults).native)
        var posted: [String] = []
        watcher.postNative = { posted.append($0.id) }
        watcher.deliver(done, isAppActive: false)
        #expect(posted == [done.id])
        watcher.deliver(info, isAppActive: true)
        #expect(watcher.activeToasts.isEmpty)
        #expect(watcher.readIDs.contains(info.id))
        defaults.set(false, forKey: NotificationSettings.questionsKey)
        var received: SessionAttention?
        watcher.onEvent = { received = $0 }
        watcher.deliver(question, isAppActive: true)
        #expect(received == question) // settings never suppress Inbox state
        #expect(watcher.activeToasts.isEmpty)
        #expect(watcher.history == [question, info, done])
        #expect(posted == [done.id])
    }

    @Test @MainActor func independentDeliveryToggles() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: NotificationSettings.questionPanelKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        for inApp in [true, false] {
            for native in [true, false] {
                for backgroundOnly in [true, false] {
                    defaults.set(inApp, forKey: NotificationSettings.inAppKey)
                    defaults.set(native, forKey: NotificationSettings.nativeKey)
                    defaults.set(backgroundOnly, forKey: NotificationSettings.backgroundOnlyKey)
                    let watcher = NotificationWatcher(defaults: defaults)
                    var posted: [String] = []
                    watcher.postNative = { posted.append($0.id) }
                    watcher.deliver(.init(id: "a", sessionID: "a", kind: "question", message: "Choose"), isAppActive: true)
                    watcher.deliver(.init(id: "b", sessionID: "b", kind: "completed", message: "Done"), isAppActive: false)
                    #expect(watcher.activeToasts.map(\.id) == (inApp ? ["a"] : []))
                    #expect(posted == (native ? (backgroundOnly ? ["b"] : ["a", "b"]) : []))
                    #expect(watcher.history.count == 2)
                }
            }
        }
    }

    @Test @MainActor func escalationRequiresContinuousAbsenceAndUnacknowledgedAction() async throws {
        let watcher = NotificationWatcher(defaults: Self.toastDefaults(), escalationDelay: 0)
        var foreground = true
        watcher.isForeground = { foreground }
        var posted: [String] = []
        watcher.postNative = { posted.append($0.id) }
        for id in ["waiting", "read", "snoozed", "resolved", "closed", "completed", "peeked"] {
            watcher.deliver(.init(id: id, sessionID: id, kind: id == "completed" ? id : "question", message: id))
        }
        watcher.dismissToast(id: "waiting") // automatic timeout, not acknowledgement
        watcher.closeCard(id: "closed")
        watcher.acknowledge(sessionID: "read")
        watcher.resolve(sessionID: "resolved")
        watcher.peek(try #require(watcher.history.first { $0.id == "peeked" }))
        watcher.snooze(try #require(watcher.history.first { $0.id == "snoozed" }), minutes: 5)
        #expect(posted.isEmpty)
        foreground = false
        watcher.focusChanged()
        foreground = true
        watcher.focusChanged()
        try await Task.sleep(for: .milliseconds(30))
        #expect(posted.isEmpty)
        foreground = false
        watcher.focusChanged()
        watcher.deliver(.init(id: "away", sessionID: "away", kind: "blocked", message: "Away"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(posted == ["away", "waiting"])
        foreground = true
        watcher.focusChanged()
        foreground = false
        watcher.focusChanged()
        try await Task.sleep(for: .milliseconds(30))
        #expect(posted == ["away", "waiting"])
    }

    @Test @MainActor func historyAndRepliesAreIndependentOfDismissal() async {
        let watcher = NotificationWatcher(defaults: Self.toastDefaults())
        let q = SessionAttention(id: "q", sessionID: "s", kind: "question", message: "Which?")
        let next = SessionAttention(id: "next", sessionID: "s", kind: "blocked", message: "Need access")
        watcher.deliver(q, isAppActive: true)
        watcher.dismissToast(id: q.id)
        #expect(watcher.readIDs.isEmpty)
        watcher.markAllRead()
        #expect(watcher.resolvedIDs.isEmpty)
        watcher.snooze(q, minutes: 5)
        watcher.deliver(next, isAppActive: true)
        watcher.deliver(next, isAppActive: true)
        #expect(watcher.history == [next, q])
        #expect(watcher.resolvedIDs == [q.id])
        #expect(await watcher.reply(next, answer: "no handler") == false)
        var answers: [String] = []
        watcher.onSendReply = { _, text, _ in answers.append(text); return true }
        #expect(await watcher.reply(q, answer: "stale") == false)
        #expect(await watcher.reply(next, answer: "  ") == false)
        #expect(await watcher.reply(next, answer: " retry "))
        #expect(await watcher.reply(next, answer: "again") == false)
        #expect(answers == ["retry"])
        #expect(watcher.resolvedIDs == [q.id, next.id])
    }

    @Test @MainActor func mutedSessionStillReceivesApprovalsAndFailures() {
        let watcher = NotificationWatcher(defaults: Self.toastDefaults())
        let done = SessionAttention(id: "d", sessionID: "s", kind: "completed", message: "Done")
        watcher.toggleMute(done)
        watcher.deliver(done, isAppActive: true)
        #expect(watcher.activeToasts.isEmpty)
        for kind in ["approval", "failed"] {
            let event = SessionAttention(id: kind, sessionID: "s", kind: kind, message: kind)
            watcher.deliver(event, isAppActive: true)
            #expect(watcher.activeToasts == [event])
            #expect(event.isActionable && !event.isPersistentAttention)
            watcher.resolve(sessionID: "s", id: kind)
            #expect(watcher.activeToasts.isEmpty)
        }
    }

    @Test @MainActor func scansRetryPartialTrafficAndDeliverReplacedAttentionOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let watcher = NotificationWatcher(directory: directory, defaults: Self.toastDefaults())
        var ids: [String] = []
        var traffic = 0
        watcher.onEvent = { ids.append($0.id) }
        watcher.onTraffic = { _ in traffic += 1 }
        watcher.postNative = { _ in }
        let event = directory.appendingPathComponent("event.json")
        let cue = directory.appendingPathComponent("test.traffic.json")
        try Data("{".utf8).write(to: cue)
        for id in ["first", "second"] {
            let attention = SessionAttention(id: id, sessionID: "s", kind: "info", message: "Hello")
            try JSONEncoder().encode(attention).write(to: event, options: .atomic)
            watcher.scanDirectoryNow()
            watcher.scanDirectoryNow()
            let deadline = Date().addingTimeInterval(3)
            while ids.last != id && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(ids.last == id)
            let json = #"{"source":"s","target":"t","operation":"ask_host","timestamp":1}"#
            try Data(json.utf8).write(to: cue, options: .atomic)
        }
        #expect(ids == ["first", "second"])
        #expect(traffic == 1)
    }

    @Test @MainActor func watcherDeallocatesCleanlyWithoutTrapping() {
        var watcher: NotificationWatcher? = NotificationWatcher(
            directory: FileManager.default.temporaryDirectory
        )
        watcher?.deliver(
            SessionAttention(id: "d1", sessionID: "s1", kind: "info", message: "Hi"),
            isAppActive: true
        )
        watcher = nil
        #expect(watcher == nil)
    }

    @Test func summarizeInboxPromptIncludesScopeAndGuidelines() {
        let scoped = Conductor.summarizeInboxPrompt(projectName: "pcode")
        #expect(scoped.contains("for pcode"))
        #expect(scoped.contains("list_workspace_sessions"))
        #expect(scoped.contains("attention"))

        let global = Conductor.summarizeInboxPrompt(projectName: nil)
        #expect(global.contains("across my projects"))
    }

    @Test @MainActor func notificationActionRowWrapsInNarrowWidthWithoutOverflow() {
        func actionRowSize(width: CGFloat) -> CGSize {
            let row = ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Button("Peek") {}.fixedSize()
                    Button("Open") {}.fixedSize()
                    Spacer(minLength: 8)
                    Button("Snooze") {}.fixedSize()
                    Image(systemName: "bell").fixedSize()
                }
                ChipFlowLayout(spacing: 8) {
                    Button("Peek") {}.fixedSize()
                    Button("Open") {}.fixedSize()
                    Button("Snooze") {}.fixedSize()
                    Image(systemName: "bell").fixedSize()
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .frame(width: width)
            return NSHostingView(rootView: row).fittingSize
        }

        let wide = actionRowSize(width: 340)
        let narrow = actionRowSize(width: 110)
        #expect(wide.width <= 340.5)
        #expect(narrow.width <= 110.5)
        #expect(narrow.height > wide.height)
    }
}
