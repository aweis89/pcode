import Foundation
import Testing
@testable import Ghostty

/// `PCodeSidebarRowProps`: what the list resolves for each sidebar row, and the equality
/// that lets SwiftUI skip rows a selection or Peek change doesn't touch.
@Suite
@MainActor
struct PCodeSidebarRowPropsTests {
    final class FakeSource: PCodeSidebarRowPropsSource {
        var selected: UUID?
        var resolutions: [String: PCodeSidebarStatus.Resolution] = [:]
        var unreadKeys: Set<String> = []
        var starred: Set<String> = []
        var schedules: [String: String] = [:]
        var paneInfo: PCodeSessionInfo?
        var hosts: [String: PCodeHostStatus] = [:]

        func statusResolution(for row: PCodeSidebarRow) -> PCodeSidebarStatus.Resolution {
            resolutions[row.id] ?? .init(
                activity: .idle, hasUnderlyingFailure: false, isFailureAcknowledged: false, failureReason: nil)
        }
        func isUnread(_ row: PCodeSidebarRow) -> Bool { unreadKeys.contains(row.id) }
        func isStarred(_ sessionID: String?) -> Bool { sessionID.map(starred.contains) ?? false }
        func scheduleTitle(forSession sessionID: String?) -> String? { sessionID.flatMap { schedules[$0] } }
        func info(for pane: PCodeSessionPane) -> PCodeSessionInfo? { paneInfo }
        func hostStatus(forSession sessionID: String) -> PCodeHostStatus? { hosts[sessionID] }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeInfo(_ id: String, label: String = "Saved", updated: String = "2027-01-15T07:00:00+00:00") throws
        -> PCodeSessionInfo
    {
        let json = """
        {"id":"\(id)","workspace":"/tmp/proj","updated":"\(updated)","title":"\(label)","turns":1}
        """
        return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
    }

    private func make(
        _ row: PCodeSidebarRow,
        _ source: FakeSource,
        peeked: String? = nil,
        folderName: String? = nil,
        forkEntry: PCodeSidebarForkTree.Entry? = nil
    ) -> PCodeSidebarRowProps {
        PCodeSidebarRowProps.make(
            row: row,
            source: source,
            isPeeked: { _, sessionID in peeked != nil && sessionID == peeked },
            now: now,
            folderName: folderName,
            forkEntry: forkEntry)
    }

    @Test func recentRowResolvesTextAndFlagsFromTheWorkspace() throws {
        let info = try makeInfo("r1", label: "Recent title")
        let source = FakeSource()
        let failed = PCodeSidebarStatus.Resolution(
            activity: .failed, hasUnderlyingFailure: true, isFailureAcknowledged: false, failureReason: "boom")
        source.resolutions["recent-r1"] = failed
        source.unreadKeys = ["recent-r1"]
        source.starred = ["r1"]
        source.schedules = ["r1": "Nightly"]

        let props = make(.recent(info), source, peeked: "r1", folderName: "proj")

        #expect(props.state.content == .session(
            title: "Recent title",
            subtitle: PCodeWorkspace.sessionSubtitle(
                folderName: "proj", worktreeName: info.worktreeName, updatedDate: info.updatedDate, now: now),
            ageText: PCodeWorkspace.relativeTime(info.updatedDate, now: now)))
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
            subtitle: PCodeWorkspace.sessionSubtitle(
                folderName: nil, worktreeName: info.worktreeName, updatedDate: info.updatedDate, now: now),
            ageText: PCodeWorkspace.relativeTime(info.updatedDate, now: now)))

        source.hosts["d1"] = PCodeHostStatus(
            hostID: "h1", pid: 1, sessionID: "d1", state: "idle",
            title: "Live title", outcome: "", turns: 1, unseen: false, updated: 0)
        guard case .session(let title, _, _) = make(.dormant(info), source).state.content else {
            Issue.record("dormant row should have session content")
            return
        }
        #expect(title == PCodeWorkspace.displayTitle(paneTitle: "Live title", savedLabel: "Saved label"))
    }

    @Test func hostedRowUsesTheHostedTitleAndDate() throws {
        let info = try makeInfo("h1", label: "Saved")
        let host = PCodeHostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Hosted title", outcome: "", turns: 1, unseen: false, updated: 1_799_999_000)
        let hosted = PCodeHostedSession(info: info, host: host)
        let props = make(.hosted(hosted), FakeSource())
        #expect(props.state.content == .session(
            title: hosted.title,
            subtitle: PCodeWorkspace.sessionSubtitle(
                folderName: nil, worktreeName: info.worktreeName, updatedDate: hosted.updatedDate, now: now),
            ageText: PCodeWorkspace.relativeTime(hosted.updatedDate, now: now)))

        // A new live title or heartbeat time is a change.
        let retitled = PCodeHostedSession(info: info, host: PCodeHostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Renamed", outcome: "", turns: 1, unseen: false, updated: 1_799_999_000))
        #expect(make(.hosted(retitled), FakeSource()) != props)
        let later = PCodeHostedSession(info: info, host: PCodeHostStatus(
            hostID: "h1", pid: 1, sessionID: "h1", state: "working",
            title: "Hosted title", outcome: "", turns: 1, unseen: false, updated: 1_799_999_600))
        #expect(make(.hosted(later), FakeSource()) != props)
        #expect(make(.hosted(hosted), FakeSource()) == props)
    }

    @Test func paneRowCarriesSelectionInfoAndClock() throws {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "p1")
        let source = FakeSource()
        source.paneInfo = try makeInfo("p1")

        let unselected = make(.pane(pane), source)
        #expect(unselected.state.content == .pane(info: source.paneInfo, now: now))
        #expect(unselected.state.sessionID == "p1")
        #expect(!unselected.state.isSelected)

        source.selected = pane.id
        let selected = make(.pane(pane), source)
        #expect(selected.state.isSelected)
        #expect(selected != unselected)

        // A different pane object is a different row even with the same state.
        let twin = PCodeSessionPane(composer: session, directory: dir, sessionID: "p1")
        source.selected = nil
        #expect(make(.pane(twin), source) != unselected)
        #expect(make(.pane(pane), source) == unselected)

        // New saved info or an age-clock tick is a change.
        source.paneInfo = try makeInfo("p1", label: "Renamed")
        #expect(make(.pane(pane), source) != unselected)
        source.paneInfo = try makeInfo("p1")
        let tick = PCodeSidebarRowProps.make(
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
        func entry(depth: Int, collapsed: Bool) -> PCodeSidebarForkTree.Entry {
            PCodeSidebarForkTree.Entry(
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
}
