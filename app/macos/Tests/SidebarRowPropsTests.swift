import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

/// `SidebarRowProps`: what the list resolves for each sidebar row, and the equality
/// that lets SwiftUI skip rows a selection or Peek change doesn't touch.
@Suite
@MainActor
struct SidebarRowPropsTests {
    final class FakeSource: SidebarRowPropsSource {
        var selected: UUID?
        var reviewItems: [String: ReviewItem] = [:]
        var overrides: [String: ReviewMode] = [:]
        func reviewOverride(sessionID: String) -> ReviewMode? { overrides[sessionID] }
        var trafficCues: [String: SessionTraffic.Cue] = [:]
        var resolutions: [String: SidebarStatus.Resolution] = [:]
        var unreadKeys: Set<String> = []
        var starred: Set<String> = []
        var schedules: [String: String] = [:]
        var paneInfo: SessionInfo?
        var activitySince: Date?
        func observedSince(_ activity: SessionPane.Activity, for pane: SessionPane) -> Date? { activitySince }
        var hosts: [String: HostStatus] = [:]

        func statusResolution(for row: SidebarRow) -> SidebarStatus.Resolution {
            resolutions[row.id] ?? .init(
                activity: .idle, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil)
        }
        func isUnread(_ row: SidebarRow) -> Bool { unreadKeys.contains(row.id) }
        func isStarred(_ sessionID: String?) -> Bool { sessionID.map(starred.contains) ?? false }
        func scheduleTitle(forSession sessionID: String?) -> String? { sessionID.flatMap { schedules[$0] } }
        func info(for pane: SessionPane) -> SessionInfo? { paneInfo }
        func hostStatus(forSession sessionID: String) -> HostStatus? { hosts[sessionID] }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeInfo(_ id: String, label: String = "Saved", updated: String = "2027-01-15T07:00:00+00:00") throws
        -> SessionInfo
    {
        let json = """
        {"id":"\(id)","workspace":"/tmp/proj","updated":"\(updated)","title":"\(label)","turns":1}
        """
        return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    private func make(
        _ row: SidebarRow,
        _ source: FakeSource,
        peeked: String? = nil,
        folderName: String? = nil,
        forkEntry: SidebarForkTree.Entry? = nil
    ) -> SidebarRowProps {
        SidebarRowProps.make(
            row: row,
            source: source,
            isPeeked: { _, sessionID in peeked != nil && sessionID == peeked },
            now: now,
            folderName: folderName,
            forkEntry: forkEntry)
    }

    @Test func reviewAndMenuInvalidateOnlyTheAffectedRowNotEveryPoll() throws {
        let source = FakeSource()
        let row = SidebarRow.dormant(try makeInfo("s"))
        let other = SidebarRow.recent(try makeInfo("other"))
        let before = make(row, source)
        let unrelated = make(other, source)
        source.overrides["s"] = .automatic
        let explicit = make(row, source)
        #expect(before != explicit)
        #expect(explicit.state.reviewOverride == .automatic)
        let snapshot = WorkSnapshot(
            sessionID: "s", status: .waiting, reason: "CI pending", source: .pullRequest, number: 42)
        source.reviewItems["s"] = .init(project: "p", title: "Session", snapshot: snapshot, checkedAt: now)
        let waiting = make(row, source)
        #expect(waiting != explicit)
        #expect(waiting.state.review?.number == 42)
        #expect(waiting.state.review?.help == "PR #42 · Waiting\nCI pending")
        source.reviewItems["s"] = .init(
            project: "p", title: "Session", snapshot: snapshot, checkedAt: now.addingTimeInterval(30))
        #expect(make(row, source) == waiting)
        #expect(make(other, source) == unrelated)
    }

    @Test func deliveryKeepsItsSourceWithoutReplacingFailureOrRepeatingSessionStatus() throws {
        typealias Badge = SidebarRowProps.ReviewBadge
        let done = WorkSnapshot(sessionID: "s", status: .done, reason: "Read only")
        #expect(Badge(done, activity: .idle) == nil)
        let blocked = WorkSnapshot(sessionID: "s", status: .blocked, reason: "Needs input")
        #expect(Badge(blocked, activity: .waiting) == nil)
        #expect(Badge(blocked, activity: .failed) == nil)
        #expect(Badge(blocked, activity: .idle)?.status == .blocked)
        let local = WorkSnapshot(sessionID: "s", status: .done, reason: "Merged", source: .local)
        #expect(Badge(local, activity: .failed) == nil)
        for source in [WorkSnapshot.Source.session, .local, .pullRequest] {
            for status in [WorkSnapshot.Status.done, .unverified] {
                let quiet = WorkSnapshot(sessionID: "s", status: status, reason: "", source: source)
                let delivered = source != .session && status == .done
                #expect((Badge(quiet, activity: .idle)?.status == .done) == delivered)
                #expect(Badge(quiet, activity: .running) == nil)
            }
        }
        let review = WorkSnapshot(sessionID: "s", status: .review, reason: "Inspect diff", source: .local)
        let badge = try #require(Badge(review, activity: .failed))
        #expect(badge.help == "Local changes · Review\nInspect diff")
        #expect(Badge(blocked, activity: .idle)?.help.contains("Needs intervention") == true)
        let value = SessionRow<EmptyView>.stateDescription(
            unread: true, activity: .failed, reviewHelp: badge.help)
        #expect(value == "Unread, Failed, Local changes · Review\nInspect diff")
    }

    @Test func bulkReadRequiresAnUnreadDeliveredChange() throws {
        let row = SidebarRow.recent(try makeInfo("s"))
        var facts = SidebarRowFacts(unseenIDs: ["s"], trackedWork: TrackedWorkIndex(["p": []]))
        #expect(!facts.canMarkCompletedRead(row))
        for source in [WorkSnapshot.Source.session, .local, .pullRequest] {
            for status in [WorkSnapshot.Status.done, .waiting, .unverified, .blocked, .review, .manual] {
                let snapshot = WorkSnapshot(sessionID: "s", status: status, reason: "", source: source)
                facts.reviewItems["s"] = ReviewItem(project: "p", title: "", snapshot: snapshot, checkedAt: now)
                #expect(facts.canMarkCompletedRead(row) == (source != .session && status == .done))
            }
        }
        let delivered = WorkSnapshot(sessionID: "s", status: .done, reason: "Merged", source: .local)
        facts.reviewItems["s"] = ReviewItem(project: "p", title: "", snapshot: delivered, checkedAt: now)
        facts.trackedWork = TrackedWorkIndex(snapshots: ["p": .unavailable], previous: facts.trackedWork)
        #expect(!facts.canMarkCompletedRead(row))
        facts.trackedWork = TrackedWorkIndex(["p": []])
        #expect(facts.canMarkCompletedRead(row))
        facts.starredIDs = ["s"]
        #expect(!facts.canMarkCompletedRead(row))
        facts.starredIDs = []
        facts.unseenIDs = []
        #expect(!facts.canMarkCompletedRead(row))
    }

    @Test func trafficChangesOnlyTheTwoEndpointRowsAndExpires() throws {
        let source = FakeSource()
        let sender = SidebarRow.recent(try makeInfo("from"))
        let receiver = SidebarRow.dormant(try makeInfo("to"))
        let other = SidebarRow.recent(try makeInfo("other"))
        let before = [sender, receiver, other].map { make($0, source) }
        let payload = #"{"source":"from","target":"to","operation":"ask_host","timestamp":1800000000}"#
        let event = try JSONDecoder().decode(SessionTraffic.self, from: Data(payload.utf8))
        source.trafficCues = event.cues(now: now)
        let after = [sender, receiver, other].map { make($0, source) }
        #expect(before[0] != after[0])
        #expect(before[1] != after[1])
        #expect(before[2] == after[2])
        #expect(after[0].state.traffic?.outgoing == true)
        #expect(after[1].state.traffic?.outgoing == false)
        #expect(after[1].state.traffic?.help == "Received a question from another session")
        #expect(event.cues(now: now.addingTimeInterval(6)).isEmpty)
        let loop = SessionTraffic(source: "a", target: "a", operation: .send, timestamp: now.timeIntervalSince1970)
        #expect(loop.cues(now: now).isEmpty)
    }

    @Test func recentRowResolvesTextAndFlagsFromTheWorkspace() throws {
        let info = try makeInfo("r1", label: "Recent title")
        let source = FakeSource()
        let failed = SidebarStatus.Resolution(
            activity: .failed, hasUnderlyingFailure: true, isFailureAcknowledged: false, failureReason: "boom")
        source.resolutions["recent-r1"] = failed
        source.unreadKeys = ["recent-r1"]
        source.starred = ["r1"]
        source.schedules = ["r1": "Nightly"]

        let props = make(.recent(info), source, peeked: "r1", folderName: "proj")

        #expect(props.state.content == .session(
            title: "Recent title",
            subtitle: SidebarRowList.sessionSubtitle(
                folderName: "proj", worktreeName: info.worktreeName, updatedDate: info.updatedDate, now: now),
            ageText: TimeFormat.relative(info.updatedDate, now: now)))
        #expect(props.state.sessionID == "r1")
        #expect(props.state.folderName == "proj")
        #expect(props.state.resolution == failed)
        #expect(props.state.unread)
        #expect(props.state.isPinned)
        #expect(props.state.isPeeked)
        #expect(!props.state.isSelected)
        #expect(props.state.scheduleTitle == "Nightly")
        #expect(props.state.forkLayout == nil)
    }

    @Test func dormantRowPrefersTheLiveHostTitle() throws {
        let info = try makeInfo("d1", label: "Saved label")
        let source = FakeSource()
        #expect(make(.dormant(info), source).state.content == .session(
            title: "Saved label",
            subtitle: SidebarRowList.sessionSubtitle(
                folderName: nil, worktreeName: info.worktreeName, updatedDate: info.updatedDate, now: now),
            ageText: TimeFormat.relative(info.updatedDate, now: now)))

        source.hosts["d1"] = HostStatus(
            hostID: "h1", pid: 1, sessionID: "d1", state: "idle",
            title: "Live title", outcome: "", turns: 1, unseen: false, updated: 0)
        guard case .session(let title, _, _) = make(.dormant(info), source).state.content else {
            Issue.record("dormant row should have session content")
            return
        }
        #expect(title == SidebarRowFacts.displayTitle(paneTitle: "Live title", savedLabel: "Saved label"))
    }

    @Test func hostedRowUsesTheHostedTitleAndDate() throws {
        let info = try makeInfo("h1", label: "Saved")
        let host = HostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Hosted title", outcome: "", turns: 1, unseen: false, updated: 1_799_999_000)
        let hosted = HostedSession(info: info, host: host)
        let props = make(.hosted(hosted), FakeSource())
        #expect(props.state.content == .session(
            title: hosted.title,
            subtitle: SidebarRowList.sessionSubtitle(
                folderName: nil, worktreeName: info.worktreeName, updatedDate: hosted.updatedDate, now: now),
            ageText: TimeFormat.relative(hosted.updatedDate, now: now)))

        // A new live title or heartbeat time is a change.
        let retitled = HostedSession(info: info, host: HostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Renamed", outcome: "", turns: 1, unseen: false, updated: 1_799_999_000))
        #expect(make(.hosted(retitled), FakeSource()) != props)
        let later = HostedSession(info: info, host: HostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Hosted title", outcome: "", turns: 1, unseen: false, updated: 1_799_999_600))
        #expect(make(.hosted(later), FakeSource()) != props)
        #expect(make(.hosted(hosted), FakeSource()) == props)
    }

    @Test func paneRowCarriesSelectionInfoAndClock() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "p1")
        let source = FakeSource()
        source.paneInfo = try makeInfo("p1")

        source.activitySince = now.addingTimeInterval(-120)
        source.resolutions[SidebarRow.pane(pane).id] = .init(
            activity: .running, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil)
        let recent = make(.pane(pane), source, folderName: "proj")
        #expect(recent.state.activitySince == source.activitySince)
        source.activitySince = nil
        #expect(make(.pane(pane), source, folderName: "proj") != recent)
        source.resolutions.removeAll()

        let unselected = make(.pane(pane), source)
        #expect(unselected.state.content == .pane(info: source.paneInfo, now: now))
        #expect(unselected.state.sessionID == "p1")
        #expect(!unselected.state.isSelected)

        source.selected = pane.id
        let selected = make(.pane(pane), source)
        #expect(selected.state.isSelected)
        #expect(selected != unselected)

        // A different pane object is a different row even with the same state.
        let twin = SessionPane(composer: session, directory: dir, sessionID: "p1")
        source.selected = nil
        #expect(make(.pane(twin), source) != unselected)
        #expect(make(.pane(pane), source) == unselected)

        // New saved info or an age-clock tick is a change.
        source.paneInfo = try makeInfo("p1", label: "Renamed")
        #expect(make(.pane(pane), source) != unselected)
        source.paneInfo = try makeInfo("p1")
        let tick = SidebarRowProps.make(
            row: .pane(pane), source: source, isPeeked: { _, _ in false }, now: now.addingTimeInterval(60))
        #expect(tick != unselected)
    }

    @Test func equalityCatchesEveryStateChangeButNotRebuilds() throws {
        let info = try makeInfo("r1")
        let source = FakeSource()
        let base = make(.recent(info), source)

        // Rebuilt from unchanged state: equal, so SwiftUI skips the row.
        #expect(make(.recent(info), source) == base)
        // Selection or Peek elsewhere doesn't touch this row.
        source.selected = UUID()
        #expect(make(.recent(info), source) == base)
        #expect(make(.recent(info), source, peeked: "other") == base)

        #expect(make(.recent(info), source, peeked: "r1") != base)
        #expect(make(.recent(info), source, folderName: "proj") != base)
        source.unreadKeys = ["recent-r1"]
        #expect(make(.recent(info), source) != base)
        source.unreadKeys = []
        source.starred = ["r1"]
        #expect(make(.recent(info), source) != base)
        source.starred = []
        source.schedules = ["r1": "Nightly"]
        #expect(make(.recent(info), source) != base)
        source.schedules = [:]
        // The menu reads the acknowledgment, which doesn't change the displayed activity.
        source.resolutions["recent-r1"] = .init(
            activity: .idle, hasUnderlyingFailure: true, isFailureAcknowledged: true, failureReason: nil)
        #expect(make(.recent(info), source) != base)
        source.resolutions = [:]
        #expect(make(.recent(info), source) == base)

        // New saved info (e.g. a later `updated`) or another kind of row is a change.
        let updated = try makeInfo("r1", updated: "2027-01-15T07:10:00+00:00")
        #expect(make(.recent(updated), source) != base)
        #expect(make(.dormant(info), source) != base)
    }

    @Test func forkLayoutIsComparedWithoutTheRow() throws {
        let info = try makeInfo("f1")
        let source = FakeSource()
        func entry(depth: Int, collapsed: Bool) -> SidebarForkTree.Entry {
            SidebarForkTree.Entry(
                row: .recent(info), depth: depth, isFork: depth > 0, directChildCount: 2,
                totalDescendantCount: 3, isCollapsed: collapsed, parentTitle: depth > 0 ? "Parent" : nil)
        }
        let base = make(.recent(info), source, forkEntry: entry(depth: 1, collapsed: false))
        #expect(base.state.forkLayout?.depth == 1)
        #expect(base.state.forkLayout?.collapseControl == .manual(count: 2, isCollapsed: false))
        #expect(make(.recent(info), source, forkEntry: entry(depth: 1, collapsed: false)) == base)
        #expect(make(.recent(info), source, forkEntry: entry(depth: 1, collapsed: true)) != base)
        #expect(make(.recent(info), source, forkEntry: entry(depth: 2, collapsed: false)) != base)
        #expect(make(.recent(info), source) != base)
    }

    // MARK: Pending selection

    @Test func pendingRowDrawsSelectedInPlaceOfTheSelectedPane() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "p1")
        let recent = try makeInfo("r1")
        let source = FakeSource()
        source.selected = pane.id
        func make(_ row: SidebarRow, pending: String?) -> SidebarRowProps {
            SidebarRowProps.make(
                row: row, source: source, isPeeked: { _, _ in false }, pendingRowKey: pending, now: now)
        }

        #expect(make(.pane(pane), pending: nil).state.isSelected)
        #expect(!make(.recent(recent), pending: nil).state.isSelected)

        // A click on the recent row: it takes the highlight before any pane exists for it.
        let key = SidebarRow.recent(recent).key
        #expect(make(.recent(recent), pending: key).state.isSelected)
        #expect(make(.dormant(recent), pending: key).state.isSelected)
        #expect(!make(.pane(pane), pending: key).state.isSelected)
        // Only the two rows involved change, so only they redraw.
        let other = try makeInfo("r2")
        #expect(make(.recent(other), pending: key) == make(.recent(other), pending: nil))
    }

    /// Collects the deferred work so a test decides when "the highlight is on screen".
    private final class Display {
        var pending: [() -> Void] = []
        func flush() {
            let work = pending
            pending = []
            work.forEach { $0() }
        }
    }

    @Test func choosingHighlightsFirstAndShowsAfterDisplay() {
        let display = Display()
        let selection = PendingSelection(afterDisplay: { display.pending.append($0) })
        var shown: [String] = []

        selection.choose("s:a") { shown.append("a") }
        #expect(selection.rowKey == "s:a")
        #expect(shown.isEmpty)

        display.flush()
        #expect(shown == ["a"])
        // Still highlighted until the selection settles it.
        #expect(selection.rowKey == "s:a")
        selection.settle()
        #expect(selection.rowKey == nil)
    }

    @Test func repeatedAndOvertakenClicksShowOnce() {
        let display = Display()
        let selection = PendingSelection(afterDisplay: { display.pending.append($0) })
        var shown: [String] = []

        // The impatient second click on the same row is not a second switch.
        selection.choose("s:a") { shown.append("a") }
        selection.choose("s:a") { shown.append("a again") }
        // Another row before the first is shown: only the last one is.
        selection.choose("s:b") { shown.append("b") }
        #expect(selection.rowKey == "s:b")
        display.flush()
        #expect(shown == ["b"])

        // Back to a row that was overtaken works once the earlier choice settled.
        selection.settle()
        selection.choose("s:a") { shown.append("a") }
        display.flush()
        #expect(shown == ["b", "a"])
    }

    @Test func settlingAnotherRowOrBeforeDisplayIsHandled() {
        let display = Display()
        let selection = PendingSelection(afterDisplay: { display.pending.append($0) })
        var shown: [String] = []

        selection.choose("s:a") { shown.append("a") }
        // A keyed settle for some other row leaves this one pending.
        selection.settle("s:other")
        #expect(selection.rowKey == "s:a")
        // Selected some other way (a shortcut) before the click's turn came: dropped.
        selection.settle()
        display.flush()
        #expect(shown.isEmpty)

        // Shown but still highlighted (its session is slow to open): a click tries again.
        selection.choose("s:slow") { shown.append("slow") }
        display.flush()
        selection.choose("s:slow") { shown.append("slow again") }
        display.flush()
        #expect(shown == ["slow", "slow again"])
        selection.settle()
        shown = []

        // A row with no key (nothing to highlight) is shown at once.
        selection.choose("") { shown.append("blank") }
        #expect(shown == ["blank"])
        #expect(selection.rowKey == nil)
    }

    /// Stands in for the sidebar: records each key its body is evaluated with.
    private struct Probe: View {
        @ObservedObject var selection: PendingSelection
        let drawn: (String?) -> Void

        var body: some View {
            drawn(selection.rowKey)
            return Color.clear
        }
    }

    /// The point of deferring: with the real run loop, a hosted view has redrawn with
    /// the new highlight by the time the session switch starts.
    @Test(.timeLimit(.minutes(1))) func hostedViewRedrawsBeforeTheSwitchRuns() async {
        let selection = PendingSelection()
        var drawn: [String?] = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Probe(selection: selection) { drawn.append($0) })
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(drawn.last == .some(nil))

        let drawnAtSwitch: [String?] = await withCheckedContinuation { continuation in
            selection.choose("s:a") { continuation.resume(returning: drawn) }
        }
        #expect(drawnAtSwitch.last == "s:a")
    }

    /// Clicks a hosted session row at its title: a press, an optional drift, a release.
    /// The window is behind the others and not key, as when the click is what brings the
    /// app forward.
    private func selections(clicking activity: SessionPane.Activity, drift: CGFloat = 0) -> Int {
        var selected = 0
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 40),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SessionRow(title: "Session", activity: activity, onSelect: { selected += 1 }) { EmptyView() }
                .frame(width: 240, height: 40))
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()

        func send(_ type: NSEvent.EventType, x: CGFloat) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 20), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        send(.leftMouseDown, x: 100)
        if drift != 0 { send(.leftMouseDragged, x: 100 + drift) }
        send(.leftMouseUp, x: 100 + drift)
        return selected
    }

    /// A row is a button: it answers the click that brings its window forward, and one
    /// where the pointer slides a little between press and release. As a tap gesture it
    /// ignored both, so opening a session took a second click.
    @Test(.timeLimit(.minutes(1)), arguments: [SessionPane.Activity.idle, .running])
    func rowAnswersAClickThatATapGestureDrops(activity: SessionPane.Activity) {
        #expect(selections(clicking: activity) == 1)
        #expect(selections(clicking: activity, drift: 12) == 1)
    }

    /// Trailing buttons inside the row's label (such as the resting collapsed fork pill)
    /// must still intercept their own clicks rather than triggering the outer row button.
    @Test(.timeLimit(.minutes(1)))
    func trailingButtonInsideRowTakesItsOwnClick() throws {
        var selected = 0
        var toggled = 0
        let entry = SidebarForkTree.Entry(
            row: .recent(try makeInfo("parent")),
            depth: 0,
            isFork: false,
            directChildCount: 2,
            totalDescendantCount: 2,
            isCollapsed: true,
            collapseControl: .manual(count: 2, isCollapsed: true),
            parentTitle: nil
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 40),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SessionRow(
                title: "Session",
                activity: .idle,
                forkEntry: entry,
                onSelect: { selected += 1 },
                onToggleForkCollapse: { toggled += 1 }
            ) { EmptyView() }
                .frame(width: 240, height: 40))
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()

        func click(x: CGFloat) {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 20), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                else { return }
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        // Resting fork pill sits flush right inside trailing padding (rowPadding = 6).
        click(x: 222)
        #expect(toggled == 1)
        #expect(selected == 0)

        // Clicking the title area still selects the row without toggling forks.
        click(x: 80)
        #expect(selected == 1)
        #expect(toggled == 1)
    }

    /// To Do's checkmark sits at the end of the second line and takes only the clicks there:
    /// the title above it runs the full width and still opens the session.
    @Test(.timeLimit(.minutes(1)))
    func doneButtonTakesClicksOnTheSecondLineOnly() {
        var selected = 0
        var done = 0
        let size = NSSize(width: 240, height: 60)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SessionRow(
                title: "Session", folderName: "project", activity: .idle, flatSection: .todo,
                onSelect: { selected += 1 }, doneAction: .markDone, onDone: { done += 1 }
            ) { EmptyView() }
                .frame(width: size.width, height: size.height, alignment: .bottom))
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        func click(x: CGFloat, y: CGFloat) {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                else { return }
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        // From the bottom: 5.5pt of padding, then the 16pt second line.
        click(x: 225, y: 13)
        #expect(done == 1)
        #expect(selected == 0)

        click(x: 225, y: 33)
        #expect(done == 1)
        #expect(selected == 1)
    }

    @Test func stateDescriptionIncludesTrafficHelp() {
        let value = SessionRow<EmptyView>.stateDescription(
            unread: true, activity: .running, trafficHelp: "Sent message to worker")
        #expect(value == "Unread, Running, Sent message to worker")
    }

    @Test func stateDescriptionIncludesSandboxHelp() {
        let use = GUISandboxUse(apps: ["Timer", "Timer", "Notes"], isUsers: true)
        let value = SessionRow<EmptyView>.stateDescription(
            unread: false, activity: .running, sandboxHelp: use?.help)
        #expect(value == "Running, Using the GUI Sandbox: Timer and Notes (you have control)")
    }

    /// A silent turn redraws its row and says so, whether or not the session is open here.
    @Test func quietTurnIsStillRunningButSaysSo() throws {
        func resolve(state: String = "working", quiet: Date?, pane: SessionPane.Activity? = nil, waiting: Bool = false)
            -> SidebarStatus.Resolution {
            SidebarStatus.resolve(paneActivity: pane, host: HostStatus(
                hostID: "h", pid: 1, sessionID: "s", state: state, title: "", outcome: "", turns: 1,
                unseen: false, updated: 1, waitingForUser: waiting, quietSince: quiet))
        }
        for pane in [nil, SessionPane.Activity.running] {
            let quiet = resolve(quiet: now, pane: pane)
            #expect(quiet.activity == .running)
            #expect(quiet.isQuiet)
            #expect(!resolve(quiet: nil, pane: pane).isQuiet)
        }
        #expect(!resolve(quiet: now, waiting: true).isQuiet)
        #expect(!resolve(state: "idle", quiet: now).isQuiet)

        let source = FakeSource()
        let row = SidebarRow.recent(try makeInfo("s"))
        source.resolutions[row.id] = resolve(quiet: nil)
        let live = make(row, source)
        source.resolutions[row.id] = resolve(quiet: now)
        #expect(make(row, source) != live)
        #expect(SessionRow<EmptyView>.stateDescription(unread: true, activity: .running, quiet: true)
            == "Unread, Running, no recent updates")
    }

    @Test func needsYouUsesRequestTimeRatherThanLastAnswer() throws {
        let source = FakeSource()
        let row = SidebarRow.recent(try makeInfo("q"))
        source.resolutions[row.id] = .init(
            activity: .waiting, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil,
            attention: .init(id: "a", sessionID: "q", kind: "question", message: "Which?",
                             createdAt: "2027-01-15T07:57:00Z"))
        let props = SidebarRowProps.make(
            row: row, source: source, isPeeked: { _, _ in false }, now: now,
            folderName: "proj", flatSection: .needsYou)
        #expect(props.state.content == .session(title: "Saved", subtitle: "proj · 3m elapsed", ageText: "3m elapsed"))
    }

    @Test func recentUsesWorkingHostStartForElapsedTime() throws {
        let source = FakeSource()
        let host = HostStatus(
            hostID: "h", pid: 1, sessionID: "s", state: "working", title: "Working", outcome: "", turns: 1,
            unseen: false, updated: now.timeIntervalSince1970 - 120)
        let row = SidebarRow.hosted(HostedSession(info: try makeInfo("s"), host: host))
        source.resolutions[row.id] = .init(
            activity: .running, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil)
        let props = make(row, source, folderName: "proj")
        #expect(props.state.content == .session(title: "Working", subtitle: "proj · 2m elapsed", ageText: "2m elapsed"))
    }

    @Test func activeTimingUsesOnlyObservedIntervals() {
        func elapsed(_ seconds: TimeInterval) -> String? {
            SidebarRowProps.timing(
                activity: .running, since: now.addingTimeInterval(-seconds), updated: now, now: now)
        }
        #expect(elapsed(-1) == nil)
        #expect(elapsed(30) == "<1m elapsed")
        #expect(elapsed(125) == "2m elapsed")
    }

    @Test func flatSectionChangeInvalidatesRowPropsEquality() throws {
        let source = FakeSource()
        let info = try makeInfo("s1", label: "Flat row")
        let row = SidebarRow.recent(info)

        let running = SidebarRowProps.make(
            row: row,
            source: source,
            isPeeked: { _, _ in false },
            now: now,
            folderName: "pcode",
            flatSection: .running
        )
        let unread = SidebarRowProps.make(
            row: row,
            source: source,
            isPeeked: { _, _ in false },
            now: now,
            folderName: "pcode",
            flatSection: .unread
        )
        let folderMode = SidebarRowProps.make(
            row: row,
            source: source,
            isPeeked: { _, _ in false },
            now: now,
            folderName: nil,
            flatSection: nil
        )
        #expect(running != unread)
        #expect(running != folderMode)
        #expect(running.state.flatSection == SidebarFlatSectionKind.running)
        #expect(running.state.folderName == "pcode")
    }

    @Test func effectiveNowAdvancesWhenClockPredatesResponseOrActivity() {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let earlier = clock.addingTimeInterval(-120)
        let newerResponse = clock.addingTimeInterval(30)
        let realNow = clock.addingTimeInterval(330)

        // Normal case: clock is at or ahead of response -> keeps deterministic clock snapshot.
        #expect(
            SidebarRowProps.effectiveNow(
                clockNow: clock, responseDate: earlier, currentDate: { realNow }) == clock
        )
        #expect(
            SidebarRowProps.effectiveNow(
                clockNow: clock, responseDate: nil, currentDate: { realNow }) == clock
        )

        // Stale/frozen clock predating a newer response -> advances to real wall clock
        // so open rows don't stay pinned at "now".
        let recovered = SidebarRowProps.effectiveNow(
            clockNow: clock, responseDate: newerResponse, currentDate: { realNow })
        #expect(recovered == realNow)
        #expect(TimeFormat.relative(newerResponse, now: recovered) == "5m")

        // Stale clock predating a fresh running turn's start -> advances so elapsed shows immediately.
        let runningStart = clock.addingTimeInterval(15)
        let recoveredRunning = SidebarRowProps.effectiveNow(
            clockNow: clock, responseDate: earlier, activitySince: runningStart, currentDate: { realNow })
        #expect(recoveredRunning == realNow)
    }

    @Test func folderPathInvalidatesRowPropsEqualityAndFormatsRowTooltip() throws {
        let source = FakeSource()
        let info = try makeInfo("t1", label: "A very long truncated session title")
        let row = SidebarRow.recent(info)

        let withoutPath = SidebarRowProps.make(
            row: row, source: source, isPeeked: { _, _ in false }, now: now,
            folderName: "pcode", folderPath: nil)
        let withPathA = SidebarRowProps.make(
            row: row, source: source, isPeeked: { _, _ in false }, now: now,
            folderName: "pcode", folderPath: "~/p/pcode")
        let withPathB = SidebarRowProps.make(
            row: row, source: source, isPeeked: { _, _ in false }, now: now,
            folderName: "pcode", folderPath: "~/work/pcode")

        #expect(withoutPath != withPathA)
        #expect(withPathA != withPathB)
        #expect(withPathA.state.folderPath == "~/p/pcode")

        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "A very long truncated session title",
                folderPath: "~/p/pcode",
                folderName: "pcode"
            ) == "A very long truncated session title\n~/p/pcode"
        )
        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "A very long truncated session title",
                folderPath: nil,
                folderName: "pcode"
            ) == "A very long truncated session title\npcode"
        )
        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "A very long truncated session title",
                folderPath: nil,
                folderName: nil
            ) == "A very long truncated session title"
        )
        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "A very long truncated session title",
                folderPath: "  ",
                folderName: ""
            ) == "A very long truncated session title"
        )
        // Conductor profile workspace tooltips show the friendly display name instead of a raw UUID path.
        let conductorProfilePath = "~/.local/state/pcode/conductor/profiles/12345678-1234-5678-9abc-123456789abc"
        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "Morning check-in",
                folderPath: conductorProfilePath,
                folderName: "Conductor (Work)"
            ) == "Morning check-in\nConductor (Work)"
        )
        #expect(
            SessionRow<EmptyView>.rowTooltip(
                title: "Morning check-in",
                folderPath: conductorProfilePath,
                folderName: nil
            ) == "Morning check-in\nConductor"
        )
    }

    @Test func hostedRowAppliesEffectiveNowWhenActivitySincePredatesClock() throws {
        let clockNow = Date(timeIntervalSince1970: 1_800_000_000)
        let startedAfterTick = clockNow.addingTimeInterval(15)
        let realNow = clockNow.addingTimeInterval(95) // 80s elapsed -> "1m elapsed"

        let info = try makeInfo("h-live", label: "Detached running")
        let host = HostStatus(
            hostID: "h-live", pid: 42, sessionID: "h-live", state: "working",
            title: "Detached running", outcome: "", turns: 1, unseen: false,
            updated: startedAfterTick.timeIntervalSince1970)
        let hosted = HostedSession(info: info, host: host)
        let source = FakeSource()
        source.resolutions[SidebarRow.hosted(hosted).id] = .init(
            activity: .running, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil)

        let props = SidebarRowProps.make(
            row: .hosted(hosted),
            source: source,
            isPeeked: { _, _ in false },
            now: clockNow,
            folderName: "pcode",
            flatSection: .running,
            currentDate: { realNow })

        guard case .session(_, let subtitle, let ageText) = props.state.content else {
            Issue.record("Expected hosted row to have .session content")
            return
        }
        #expect(ageText == "1m elapsed")
        #expect(subtitle == "pcode · 1m elapsed")
    }

    @Test func titleDetailDisambiguatesUntitledAndCollidingTitlesOnly() {
        struct Row { let id: String?; let title: String; let project: String }
        let rows = [
            Row(id: "aaaaaaaa1111", title: SessionInfo.untitledLabel, project: "/p"),
            Row(id: "bbbbbbbb2222", title: "Record harness", project: "/p"),
            Row(id: "cccccccc3333", title: "Record harness", project: "/p"),
            // The same title in another project, and a twin row of one session, don't collide.
            Row(id: "dddddddd4444", title: "Fix CI", project: "/p"),
            Row(id: "eeeeeeee5555", title: "Fix CI", project: "/q"),
            Row(id: "ffffffff6666", title: "Solo", project: "/p"),
            Row(id: "ffffffff6666", title: "Solo", project: "/p"),
            Row(id: nil, title: SessionInfo.untitledLabel, project: "/p"),
            // Every placeholder gets an id, alone or not (`isPlaceholderTitle`).
            Row(id: "99999999aaaa", title: SessionInfo.newSessionLabel, project: "/p"),
        ]
        let details = SidebarTitleDetail.details(
            rows, sessionID: \.id, title: \.title, project: \.project)
        #expect(details == [
            "aaaaaaaa1111": "aaaaaaaa",
            "bbbbbbbb2222": "bbbbbbbb",
            "cccccccc3333": "cccccccc",
            "99999999aaaa": "99999999",
        ])
    }

    @Test func titleDetailIsCarriedInStateSoTheRowRedraws() throws {
        let source = FakeSource()
        let row = SidebarRow.recent(try makeInfo("s"))
        let plain = make(row, source)
        let detailed = SidebarRowProps.make(
            row: row, source: source, isPeeked: { _, _ in false }, now: now, titleDetail: "s1234567")
        #expect(plain.state.titleDetail == nil)
        #expect(detailed.state.titleDetail == "s1234567")
        #expect(plain != detailed)
    }

    @Test func untitledSessionsShareOneLabel() throws {
        let json = #"{"id":"u","workspace":"/tmp/proj","updated":"2027-01-15T07:00:00+00:00","turns":0}"#
        let info = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        #expect(info.label == SessionInfo.untitledLabel)
    }

    @Test func titleDetailFollowsTheProjectAndJoinsTheSpokenLabel() {
        typealias Row = SessionRow<EmptyView>
        // The id is its own fixed Text after the project, so the project truncates first.
        #expect(Row.metadataDetail(folderName: "pcode", titleDetail: "a1b2c3d4") == "· a1b2c3d4")
        #expect(Row.metadataDetail(folderName: "pcode", titleDetail: nil) == nil)
        #expect(Row.metadataDetail(folderName: nil, titleDetail: "a1b2c3d4") == "a1b2c3d4")
        #expect(Row.metadataDetail(folderName: "", titleDetail: "a1b2c3d4") == "a1b2c3d4")
        #expect(Row.accessibilityTitle(title: "Untitled session", titleDetail: "a1b2c3d4", subtitle: "pcode · 3d")
            == "Untitled session, session a1b2c3d4, pcode · 3d")
        #expect(Row.accessibilityTitle(title: "Fix CI", titleDetail: nil, subtitle: "") == "Fix CI")
    }

    @Test func placeholderTitlesAreRecognisedInOnePlace() {
        #expect(SessionInfo.isPlaceholderTitle(SessionInfo.untitledLabel))
        #expect(SessionInfo.isPlaceholderTitle(SessionInfo.newSessionLabel))
        #expect(SessionInfo.isPlaceholderTitle(""))
        #expect(SessionInfo.isPlaceholderTitle("  "))
        #expect(!SessionInfo.isPlaceholderTitle("Fix CI"))
        #expect(SidebarRowFacts.displayTitle(paneTitle: "", savedLabel: nil) == SessionInfo.newSessionLabel)
    }

    @Test func paneTitleSignalFiresOnRetitleNotOnSubscribeOrRepeats() {
        let signal = PaneTitleSignal()
        let a = CurrentValueSubject<String, Never>("New session")
        let b = CurrentValueSubject<String, Never>("Fix CI")
        let idA = UUID(), idB = UUID()
        signal.observe([(id: idA, title: a.eraseToAnyPublisher()), (id: idB, title: b.eraseToAnyPublisher())])
        #expect(signal.revision == 0)
        a.send("New session")
        #expect(signal.revision == 0)
        a.send("Record harness")
        #expect(signal.revision == 1)
        // Re-observing keeps existing subscriptions (no replay) and drops panes that closed.
        signal.observe([(id: idA, title: a.eraseToAnyPublisher())])
        #expect(signal.revision == 1)
        b.send("Renamed")
        #expect(signal.revision == 1)
        a.send("Renamed again")
        #expect(signal.revision == 2)
    }
}
