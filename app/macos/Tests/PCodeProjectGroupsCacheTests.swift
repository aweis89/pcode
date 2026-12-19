import Combine
import Foundation
import Testing
@testable import Ghostty

/// `PCodeProjectGroupsCache`: `projectGroups` is built once and every input change
/// reaches the next read. The fixture stands in for `PCodeWorkspace` (which needs a
/// running Ghostty app) and wires the cache the same way: shared resources' `objectWillChange`,
/// its panes, and `buildProjectGroups` over its published inputs.
@MainActor
@Suite
struct PCodeProjectGroupsCacheTests {
    final class Fixture: ObservableObject {
        @Published var panes: [PCodeSessionPane] = [] {
            didSet { cache.observe(panes: panes) }
        }
        @Published var history: [PCodeSessionInfo] = []
        @Published var pinnedFolders: [String] = []
        @Published var hiddenFolders: Set<String> = []
        @Published var folderOrder: [String] = []
        let cache = PCodeProjectGroupsCache()

        init() { cache.observe(objectWillChange) }

        var groups: [PCodeProjectGroup] {
            cache.groups {
                PCodeWorkspace.buildProjectGroups(
                    panes: panes,
                    projectPathForPane: { $0.projectPath },
                    history: history,
                    detachedHostStatuses: [:],
                    pinnedFolders: pinnedFolders,
                    hiddenFolders: hiddenFolders,
                    // Stands in for `activity(for:)`, which reads pane state the workspace never publishes.
                    activityForRow: { row in
                        if case .pane(let pane) = row, pane.paneErrorDismissed { return .waiting }
                        return .idle
                    },
                    folderOrder: folderOrder)
            }
        }
    }

    private func info(_ id: String, project: String) throws -> PCodeSessionInfo {
        let json = """
        {"id":"\(id)","workspace":"\(project)","updated":"2026-03-01T00:00:00+00:00","title":"\(id)","turns":1}
        """
        return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
    }

    private let projectA = PCodeWorkspace.normalizePath("/tmp/groups-cache-a")
    private let projectB = PCodeWorkspace.normalizePath("/tmp/groups-cache-b")

    @Test func repeatedReadsWithoutChangesBuildOnce() throws {
        let fixture = Fixture()
        fixture.history = [try info("one", project: projectA)]
        let first = fixture.groups
        for _ in 0..<5 { _ = fixture.groups }
        #expect(fixture.cache.buildCount == 1)
        #expect(fixture.groups.map(\.path) == first.map(\.path))
    }

    @Test func historyChangeReachesNextRead() throws {
        let fixture = Fixture()
        fixture.history = [try info("one", project: projectA)]
        #expect(fixture.groups.map(\.path) == [projectA])
        fixture.history.append(try info("two", project: projectB))
        #expect(Set(fixture.groups.map(\.path)) == [projectA, projectB])
        #expect(fixture.cache.buildCount == 2)
    }

    @Test func pinAndHideChangesReachNextRead() throws {
        let fixture = Fixture()
        fixture.history = [try info("one", project: projectA)]
        #expect(fixture.groups.map(\.path) == [projectA])
        fixture.pinnedFolders = [projectB]
        #expect(Set(fixture.groups.map(\.path)) == [projectA, projectB])
        fixture.hiddenFolders = [projectA]
        #expect(fixture.groups.map(\.path) == [projectB])
    }

    @Test func folderOrderChangeReachesNextRead() throws {
        let fixture = Fixture()
        fixture.history = [try info("one", project: projectA), try info("two", project: projectB)]
        fixture.folderOrder = [projectA, projectB]
        #expect(fixture.groups.map(\.path) == [projectA, projectB])
        fixture.folderOrder = [projectB, projectA]
        #expect(fixture.groups.map(\.path) == [projectB, projectA])
    }

    @Test func paneStateChangeReachesNextReadWithoutWorkspacePublish() throws {
        let fixture = Fixture()
        let dir = projectA
        let session = PCodeComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, projectPath: dir, sessionID: nil)
        fixture.panes = [pane]
        let row = PCodeSidebarRow.pane(pane)
        #expect(fixture.groups.first?.rowActivities[row.key] == .idle)
        let builds = fixture.cache.buildCount
        // Only the pane announces this; the fixture (workspace) publishes nothing.
        pane.paneErrorDismissed = true
        #expect(fixture.groups.first?.rowActivities[row.key] == .waiting)
        #expect(fixture.cache.buildCount == builds + 1)
    }

    @Test func droppedPanesStopInvalidating() throws {
        let fixture = Fixture()
        let dir = projectA
        let session = PCodeComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "cafe0002", existingHostID: "cafe0002")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, projectPath: dir, sessionID: nil)
        fixture.panes = [pane]
        fixture.panes = []
        _ = fixture.groups
        let builds = fixture.cache.buildCount
        pane.paneErrorDismissed = true
        _ = fixture.groups
        #expect(fixture.cache.buildCount == builds)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func settledHistoryBuildSurvivesRepeatedMainQueueDrains() async throws {
        let fixture = Fixture()
        fixture.history = try (0..<100).map { try info("s-\($0)", project: projectA) }
        await drainMainQueue() // let the initial publication settle
        for _ in 0..<12 {
            #expect(fixture.groups.first?.recentSessions.count == 100)
            await drainMainQueue()
        }
        #expect(fixture.cache.buildCount == 1)
        fixture.history = [try info("new", project: projectB)]
        #expect(fixture.groups.map(\.path) == [projectB])
        #expect(fixture.cache.buildCount == 2)
    }

    @Test func synchronousReadDuringWillSetDoesNotPoisonNextTurn() async throws {
        let fixture = Fixture()
        let subscription = fixture.$history.dropFirst().sink { _ in _ = fixture.groups }
        defer { subscription.cancel() }
        fixture.history = [try info("new", project: projectB)]
        await drainMainQueue()
        #expect(fixture.groups.map(\.path) == [projectB])
    }

    @Test func unpublishedPaneInputsAreCheckedOncePerTurn() async {
        let cache = PCodeProjectGroupsCache()
        var waiting = false
        var checks = 0
        func read() {
            _ = cache.groups(paneInputs: {
                checks += 1
                return [.init(pane: ObjectIdentifier(cache), started: .distantPast, browserWaiting: waiting)]
            }) { [] }
        }
        read()
        read()
        #expect(checks == 1)
        await drainMainQueue()
        read()
        #expect(checks == 2)
        #expect(cache.buildCount == 1)
        waiting = true
        await drainMainQueue()
        read()
        #expect(cache.buildCount == 2)
    }

    @Test func explicitInvalidateForcesRebuild() throws {
        let fixture = Fixture()
        _ = fixture.groups
        fixture.cache.invalidate()
        _ = fixture.groups
        #expect(fixture.cache.buildCount == 2)
    }

    @Test func observingAdditionalPublisherInvalidatesCachedProfileFolderNames() throws {
        final class PublishedProfileStore: ObservableObject {
            @Published var name = "Work"
        }

        let profileID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let conductorPath = PCodeWorkspace.normalizePath(
            "/tmp/pcode-cache-state/pcode/conductor/profiles/\(profileID.uuidString.lowercased())")
        let session = try info("cond-1", project: conductorPath)
        let profileStore = PublishedProfileStore()
        let cache = PCodeProjectGroupsCache()
        // Exercise a real `@Published` (`willSet`) publisher like `PCodeProfileStore.shared.$config`.
        cache.observe(profileStore.$name)

        func buildGroups() -> [PCodeProjectGroup] {
            cache.groups {
                PCodeWorkspace.buildProjectGroups(
                    panes: [],
                    projectPathForPane: { $0.projectPath },
                    history: [session],
                    detachedHostStatuses: [:],
                    pinnedFolders: [],
                    hiddenFolders: [],
                    profileName: { $0 == profileID ? profileStore.name : nil }
                )
            }
        }

        #expect(buildGroups().first?.name == "Conductor (Work)")
        #expect(buildGroups().first?.name == "Conductor (Work)")
        #expect(cache.buildCount == 1)

        // Renaming the profile publishes on the `@Published` (`willSet`) publisher and invalidates the cache.
        profileStore.name = "Client"
        #expect(buildGroups().first?.name == "Conductor (Client)")
        #expect(cache.buildCount == 2)
    }
}
