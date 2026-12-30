import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

/// Views that observe the stores they read instead of the whole workspace: each is wired to
/// the right store, redraws when a value it shows changes, and those values are published.
@Suite
@MainActor
struct ViewObservationTests {
    private func makeWorkspace(sharing owner: Workspace? = nil) throws -> Workspace {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        return Workspace(ghostty: ghostty, sharing: owner)
    }

    private func makePane(_ sessionID: String, in directory: String) -> SessionPane {
        let session = ComposerSession(
            directory: directory, resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        return SessionPane(
            composer: session, directory: directory, projectPath: directory, sessionID: sessionID)
    }

    private func makeInfo(_ id: String, in directory: String, title: String, updated: Date = Date()) throws -> SessionInfo {
        let stamp = ISO8601DateFormatter().string(from: updated)
        let json = """
        {"id":"\(id)","workspace":"\(directory)","updated":"\(stamp)","title":"\(title)","turns":1,"status":"complete"}
        """
        return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    private func load(
        listed: [SessionInfo] = [], archived: [SessionInfo] = []
    ) -> HistoryStore.Load {
        .init(listed: listed, archived: archived, hosted: [], lockedRunning: [], stoppedEntries: [:], attention: [:], gone: [])
    }

    private func review(_ sessionID: String, project: String) -> ReviewItem {
        let work = WorkSnapshot(
            sessionID: sessionID, status: .review, reason: "Ready", source: .pullRequest, branch: "topic",
            base: "main", url: "https://github.com/example/demo/pull/12", number: 12, prState: "OPEN", prDraft: false)
        return ReviewItem(project: project, title: "Topic", snapshot: work, checkedAt: Date())
    }

    /// The objects a view observes, by identity.
    private func observed(_ view: some View) -> [ObjectIdentifier] {
        Mirror(reflecting: view).children.compactMap { child in
            switch child.value {
            case let object as ObservedObject<Workspace>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<Workspace.Resources>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<TaskBoardStore>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<HistoryStore>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<SessionAttentionStore>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<ConductorPresentation>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<ProfileStore>: return ObjectIdentifier(object.wrappedValue)
            case let object as ObservedObject<SessionPane>: return ObjectIdentifier(object.wrappedValue)
            default: return nil
            }
        }
    }

    /// Whether `view`, on screen, draws differently once `change` has run.
    private func redraws(_ view: some View, size: CGSize, after change: () -> Void) throws -> Bool {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func drawn() throws -> Data {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try #require(rep.tiffRepresentation)
        }
        // Let the first layout settle, so only the change can alter the picture.
        var before = try drawn()
        let settled = Date().addingTimeInterval(3)
        while Date() < settled {
            let next = try drawn()
            if next == before { break }
            before = next
        }
        change()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if try drawn() != before { return true }
        }
        return false
    }

    // MARK: Wiring

    @Test func eachViewObservesTheStoresItReadsAndNotTheWorkspace() throws {
        let workspace = try makeWorkspace()
        let project = "/tmp/observation-\(UUID())"
        let pane = makePane("wired", in: project)
        defer {
            pane.composer.stop()
        }
        let resources = workspace.resources
        let board = ObjectIdentifier(resources.taskBoard)
        let history = ObjectIdentifier(resources.sessionHistory)
        let attention = ObjectIdentifier(resources.attention)
        let shared = ObjectIdentifier(resources)
        let paneID = ObjectIdentifier(pane)
        let profiles = ObjectIdentifier(ProfileStore.shared)
        let task = BoardTask(id: "abc", title: "Task")
        let digest = PeekDigest(tree: ConversationTree(), plan: [])
        let theme = TranscriptTheme.make(background: .black, foreground: .white)

        func expect(_ view: some View, observes ids: [ObjectIdentifier], line: Int = #line) {
            let found = observed(view)
            #expect(Set(found) == Set(ids), "\(type(of: view)), line \(line)")
        }
        expect(TaskDetailSheet(workspace: workspace, projectPath: project, task: task) {}, observes: [board])
        expect(
            TaskPeekCard(
                workspace: workspace, projectPath: project, taskID: task.id, fallbackTask: task,
                onOpenDetail: { _ in }, onDismiss: { _ in }),
            observes: [board])
        expect(
            TodoPickerSheet(workspace: workspace, projectPath: project, currentPane: nil) {}, observes: [board])
        expect(
            TaskStartBox(
                workspace: workspace, projectPath: project, task: task, canStart: true, startHelp: "", onStarting: {}),
            observes: [])
        expect(
            TaskStartSessionButton(
                workspace: workspace, projectPath: project, task: task, canStart: true, help: "", onStarting: {}),
            observes: [])
        expect(ArchivedSessionsSheet(workspace: workspace), observes: [history, profiles])
        expect(SessionAttentionHost(workspace: workspace, pane: pane), observes: [attention, paneID])
        expect(SessionQuestionHost(workspace: workspace, pane: pane, maxHeight: 200), observes: [attention, paneID])
        expect(
            ScheduleSheet(
                workspace: workspace, target: ScheduleEditTarget(projectPath: project, schedule: nil)) {},
            observes: [])
        expect(WorkWatcher(pane: pane, workspace: workspace), observes: [shared, paneID])
        expect(ClosedWorkStatus(sessionID: "a", directory: project, project: project, workspace: workspace), observes: [shared])
        expect(
            PaneResultView(pane: pane, workspace: workspace, scope: .full, theme: theme),
            observes: [shared, paneID])
        expect(
            ClosedPeekResultView(
                sessionID: "a", digest: digest, directory: project, workspace: workspace, theme: theme,
                onShowTranscript: {}),
            observes: [board, attention])
        expect(ReviewView(workspace: workspace, sessionID: "a"), observes: [])
        expect(PastPRSection(workspace: workspace, query: "") { _ in }, observes: [shared])
        expect(
            DraftProjectControls(workspace: workspace, pane: pane, session: pane.composer),
            observes: [history, profiles, paneID])
        expect(
            ConductorSidePanel(workspace: workspace, totalWidth: 900, cardWidth: 300, isOverlay: false),
            observes: [shared, ObjectIdentifier(workspace.conductor)])
    }

    // MARK: Redraws

    @Test func archivedSessionsAppearInTheOpenSheet() throws {
        let workspace = try makeWorkspace()
        let info = try makeInfo("archived", in: "/tmp/archived", title: "Put away")
        #expect(try redraws(
            ArchivedSessionsSheet(workspace: workspace), size: CGSize(width: 560, height: 420)
        ) {
            workspace.resources.sessionHistory.accept(load(archived: [info]))
        })
    }

    @Test func anAttentionRequestShowsAndClearsItsBanner() throws {
        let workspace = try makeWorkspace()
        let id = "attention-\(UUID().uuidString.lowercased())"
        let pane = makePane(id, in: "/tmp/\(id)")
        defer {
            pane.composer.stop()
        }
        let store = workspace.resources.attention
        let event = SessionAttention(id: "q", sessionID: id, kind: "blocked", message: "No access")
        let host = SessionAttentionHost(workspace: workspace, pane: pane)
        let size = CGSize(width: 500, height: 160)
        // The control: without a change to what it shows, the picture stays put.
        #expect(try !redraws(host, size: size) { workspace.resources.reviewItems[id] = review(id, project: "/tmp") })
        #expect(try redraws(host, size: size) { store.merge(disk: [id: event], scanGeneration: store.generation) })
        #expect(try redraws(host, size: size) { store.merge(disk: [:], scanGeneration: store.generation) })
    }

    /// A question belongs above the composer, and only there.
    @Test func aQuestionShowsItsCardAndNoBanner() throws {
        let workspace = try makeWorkspace()
        let id = "question-\(UUID().uuidString.lowercased())"
        let pane = makePane(id, in: "/tmp/\(id)")
        defer {
            pane.composer.stop()
        }
        let store = workspace.resources.attention
        let event = SessionAttention(
            id: "q", sessionID: id, kind: "question", message: "Which one?", options: ["This", "That"])
        let banner = SessionAttentionHost(workspace: workspace, pane: pane)
        let card = SessionQuestionHost(workspace: workspace, pane: pane, maxHeight: 200)
        let size = CGSize(width: 500, height: 260)
        #expect(try !redraws(banner, size: size) { store.merge(disk: [id: event], scanGeneration: store.generation) })
        #expect(try redraws(card, size: size) { store.merge(disk: [:], scanGeneration: store.generation) })
    }

    /// Folding leaves only the editor's button, however often it is done, until the question
    /// is settled. Where there is no editor to hold it, one line stays.
    @Test func aFoldedQuestionIsAButtonInTheEditor() throws {
        let workspace = try makeWorkspace()
        let id = "folded-\(UUID().uuidString.lowercased())"
        let pane = makePane(id, in: "/tmp/\(id)")
        defer { pane.composer.stop() }
        let store = workspace.resources.attention
        let event = SessionAttention(
            id: "q", sessionID: id, kind: "question", message: "Which one?", options: ["This", "That"])
        store.merge(disk: [id: event], scanGeneration: store.generation)
        let draft = store.notificationWatcher.draft(for: event)
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.frame(width: 500).fixedSize()).fittingSize.height
        }
        func card(foldsIntoEditor: Bool) -> CGFloat {
            height(SessionQuestionHost(
                workspace: workspace, pane: pane, maxHeight: 200, foldsIntoEditor: foldsIntoEditor))
        }
        func button() -> CGFloat { height(SessionQuestionButton(workspace: workspace, pane: pane, scale: 1)) }
        for _ in 1...2 {
            #expect(card(foldsIntoEditor: true) > 60)
            #expect(button() == 0)
            #expect(SessionQuestionHost.foldActiveQuestion(in: workspace, pane: pane))
            #expect(card(foldsIntoEditor: true) == 0)
            #expect(card(foldsIntoEditor: false) == 40)
            #expect(button() > 0)
            draft.open()
        }
        draft.folded = true
        store.merge(disk: [:], scanGeneration: store.generation)
        #expect(button() == 0)
    }

    @Test func aReviewItemReachesAClosedSessionsStatus() throws {
        let workspace = try makeWorkspace()
        let id = "closed-\(UUID().uuidString.lowercased())"
        #expect(try redraws(
            ClosedWorkStatus(sessionID: id, directory: "/tmp/\(id)", project: "/tmp/\(id)", workspace: workspace),
            size: CGSize(width: 300, height: 40)
        ) {
            workspace.resources.reviewItems[id] = review(id, project: "/tmp/\(id)")
        })
    }

    // MARK: Publishing

    /// The saved index itself isn't published. Views that name an open session rely on it
    /// always being in the published slice, however many newer sessions its project has.
    @Test func theTitleTakesOverAPanesChecksWhenPeekCloses() async throws {
        let workspace = try makeWorkspace()
        let project = FileManager.default.temporaryDirectory.path
        let pane = makePane("a", in: project)
        func show() -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 40), styleMask: [.borderless], backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: WorkWatcher(pane: pane, workspace: workspace))
            window.orderFront(nil)
            return window
        }
        func wait(until done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        let peek = show()
        try await wait { pane.workWatch.leader != nil }
        let first = try #require(pane.workWatch.leader)
        let title = show()
        defer { title.close() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(pane.workWatch.leader == first)

        peek.contentView = nil
        peek.close()
        try await wait { pane.workWatch.leader != nil && pane.workWatch.leader != first }
        #expect(pane.workWatch.leader != nil && pane.workWatch.leader != first)
    }

    @Test func anOpenSessionsSavedNameIsAlwaysPublished() throws {
        let workspace = try makeWorkspace()
        let project = Paths.normalize("/tmp/observation-\(UUID())")
        let pane = makePane("open", in: project)
        defer {
            pane.composer.stop()
        }
        workspace.resources.panes = [pane]
        let history = workspace.resources.sessionHistory
        let newer = try (0..<(HistoryStore.initialRecentLimit + 60)).map {
            try makeInfo("newer-\($0)", in: project, title: "Newer", updated: Date())
        }
        func saved(_ title: String) throws -> [SessionInfo] {
            newer + [try makeInfo("open", in: project, title: title, updated: Date(timeIntervalSince1970: 1_700_000_000))]
        }
        history.accept(load(listed: try saved("Before")))
        history.publish()
        #expect(workspace.displayTitle(for: pane) == "Before")

        var changes = 0
        let subscription = history.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        history.accept(load(listed: try saved("After")))
        #expect(changes == 0)
        history.publish()
        #expect(changes > 0)
        #expect(workspace.displayTitle(for: pane) == "After")
    }

    @Test func handingConductorBetweenWindowsIsPublishedByTheResources() throws {
        let first = try makeWorkspace()
        let second = try makeWorkspace(sharing: first)
        let resources = first.resources
        let pane = makePane("conductor", in: "/tmp/conductor")
        defer {
            resources.conductorPresenter = nil
            resources.conductorPane = nil
            pane.composer.stop()
        }
        var changes = 0
        let subscription = resources.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        resources.conductorPresenter = first
        resources.conductorPane = pane
        #expect(changes == 1)
        #expect(first.conductorPane === pane && second.conductorPane == nil)

        var seenByFirst: SessionPane? = pane
        let after = resources.objectWillChange.sink { seenByFirst = first.conductorPane }
        defer { after.cancel() }
        first.releaseConductor()
        #expect(changes == 2)
        #expect(seenByFirst == nil && first.conductorPane == nil)
    }

    /// Conductor's stream of tokens is announced on its window alone, so a view that observes
    /// the resources sits it out, while everything the resources publish still reaches the window.
    @Test func theResourcesStillReachTheWindowButNotTheReverse() throws {
        let workspace = try makeWorkspace()
        let id = "forward-\(UUID().uuidString.lowercased())"
        var window = 0
        var shared = 0
        let subscriptions = [
            workspace.objectWillChange.sink { window += 1 },
            workspace.resources.objectWillChange.sink { shared += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        workspace.resources.reviewItems[id] = review(id, project: "/tmp/\(id)")
        #expect(window == 1 && shared == 1)
        workspace.objectWillChange.send()
        #expect(window == 2 && shared == 1)
    }
}
