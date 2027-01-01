import AppKit
import WebKit
import CoreGraphics
import Foundation
import Testing
@testable import Pcode

@Suite
struct SidebarTests {
    @MainActor @Test func newSpaceFromProjectStartsWithOnlyThatProject() {
        let root = "/tmp/projects/one"
        var draft = SpaceDraft(project: root)
        #expect(draft.isNew)
        #expect(draft.space.includesProject(root))
        #expect(!draft.space.includesProject("/tmp/projects/two"))
        draft.setIncluded(false, path: root)
        #expect(draft.space.projectScope == .explicit([]))
        #expect(SpaceDraft().space.projectScope == .all)
    }

    @MainActor @Test func editingSpaceCanExcludeRuleMatchWithoutChangingOriginal() {
        let original = Space(name: "Projects", icon: "star", profileID: UUID(),
                                         projectScope: ProjectScope(directories: ["/tmp/projects"]))
        var draft = SpaceDraft(space: original)
        draft.space.name = "  Renamed  "
        draft.icon = " "
        draft.setIncluded(false, path: "/tmp/projects/one")
        #expect(!draft.isNew)
        #expect(draft.id == original.id)
        #expect(draft.name == "Renamed")
        #expect(draft.space.icon == nil)
        #expect(draft.space.profileID == original.profileID)
        #expect(!draft.space.includesProject("/tmp/projects/one"))
        #expect(draft.space.includesProject("/tmp/projects/two"))
        #expect(original.includesProject("/tmp/projects/one"))
        draft.setIncluded(true, path: "/tmp/projects/one")
        #expect(draft.space.includesProject("/tmp/projects/one"))
    }

    @MainActor @Test func splitPagesKeepHistorySwipesOverSidebarMarkers() throws {
        let frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let root = try #require(window.contentView)
        let marker = SwipeRegion(frame: frame)
        marker.kind = .workspace
        root.addSubview(marker)
        for x in [200, 400] {
            root.addSubview(WKWebView(frame: NSRect(x: CGFloat(x), y: 0, width: 200, height: 300)))
        }
        func region(_ x: CGFloat) throws -> SwipeRegion? {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: x, y: 150),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            return SwipeRegion.region(at: event)
        }
        #expect(try region(100) === marker)
        #expect(try region(300) == nil)
        #expect(try region(500) == nil)
    }

    @Test func swipeLocksVerticalAndDiagonalScrollOutOfRowActions() {
        for x: CGFloat in [0, 5, -7] {
            var swipe = SidebarSwipe()
            swipe.move(x: 0, y: 0)
            swipe.move(x: x, y: 5)
            swipe.move(x: -120, y: 0)
            #expect(swipe.horizontal == false)
            #expect(swipe.finish(open: false) == .unchanged)
        }
    }

    @Test func leftSwipeOnlyRevealsEvenAtFullWidth() {
        var swipe = SidebarSwipe()
        swipe.move(x: -20, y: 3)
        #expect(swipe.finish(open: false) == .unchanged)
        swipe.move(x: -500, y: 0)
        #expect(swipe.finish(open: false) == .reveal)
        swipe.move(x: 510, y: 0)
        #expect(swipe.finish(open: false) == .unchanged)
    }

    @Test func rightSwipeOnlyDismissesOpenInboxActions() {
        var swipe = SidebarSwipe()
        swipe.move(x: 40, y: 1)
        #expect(swipe.finish(open: false) == .unchanged)
        swipe.move(x: 30, y: 0)
        #expect(swipe.finish(open: true) == .dismiss)
        #expect(swipe.finish(open: false) == .unchanged)
    }

    @Test func sidebarSwipeIgnoresInitialJitterAndReversesBeforeRelease() {
        var swipe = SidebarSwipe()
        swipe.move(x: 0, y: 1)
        #expect(swipe.horizontal == nil)
        swipe.move(x: -72, y: 2)
        #expect(swipe.horizontal == true)
        #expect(swipe.progress.rounded() == 1)
        swipe.move(x: 42, y: 0)
        #expect(swipe.progress.rounded() == 0)
        swipe.move(x: 500, y: 0)
        #expect(swipe.progress == -1)
    }

    @Test func workspaceEdgesResistWithoutWrappingEvenWhenBoardDisabled() {
        for count in [2, 3] {
            let first = SidebarSwipe.preview(-1, index: 0, count: count)
            let last = SidebarSwipe.preview(1, index: count - 1, count: count)
            #expect(first < 0 && first.rounded() == 0)
            #expect(last > 0 && last.rounded() == 0)
            #expect(SidebarSwipe.preview(1, index: 0, count: count) == 1)
            #expect(SidebarSwipe.preview(-1, index: 1, count: count) == -1)
        }
    }

    @Test func sidebarSwipeStepsOneTabThroughEveryTabInCustomOrder() {
        let spaces = WorkspaceSurface.available(
            added: Set(AppExtension.allCases), open: SpaceLayout(), order: "terminal,sessions,board,browser")
        #expect(spaces == [.terminal, .sessions, .board])
        var visited = [spaces[0]]
        while let next = SidebarSwipe.destination(1, from: visited.last!, in: spaces) { visited.append(next) }
        #expect(visited == spaces)
        #expect(SidebarSwipe.destination(-1, from: .board, in: spaces) == .sessions)
        #expect(SidebarSwipe.destination(-1, from: .terminal, in: spaces) == nil)
        #expect(SidebarSwipe.destination(0.4, from: .sessions, in: spaces) == nil)
        #expect(SidebarSwipe.destination(1, from: .board,
                                              in: [.sessions, .terminal]) == nil)
        let noBoard = WorkspaceSurface.available(
            added: [.terminal], open: SpaceLayout(), order: "terminal,board,sessions")
        #expect(noBoard == [.terminal, .sessions])
        #expect(SidebarSwipe.destination(1, from: .terminal, in: noBoard) == .sessions)
    }

    @Test func sidebarSwipePrioritizesSpacesWhenMultipleExist() {
        #expect(SidebarSwipe.target(spaceCount: 0) == .surfaces)
        #expect(SidebarSwipe.target(spaceCount: 1) == .surfaces)
        #expect(SidebarSwipe.target(spaceCount: 2) == .spaces)
        #expect(SidebarSwipe.target(spaceCount: 5) == .spaces)

        #expect(SidebarSwipe.spaceStep(0) == nil)
        #expect(SidebarSwipe.spaceStep(0.49) == nil)
        #expect(SidebarSwipe.spaceStep(-0.49) == nil)
        #expect(SidebarSwipe.spaceStep(0.5) == 1)
        #expect(SidebarSwipe.spaceStep(1.0) == 1)
        #expect(SidebarSwipe.spaceStep(-0.5) == -1)
        #expect(SidebarSwipe.spaceStep(-1.0) == -1)
    }

    /// The space-dot bar's `visibleRect` spans the whole unclipped sidebar; it must
    /// only claim swipes over its own bounds rather than stealing events from sibling views.
    @MainActor @Test func spaceBarSwipeRegionOnlyClaimsItsOwnBounds() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        let sidebar = SwipeRegion(frame: NSRect(x: 0, y: 0, width: 250, height: 768))
        // Never close the window: the test host quits when its last window closes.
        defer { sidebar.removeFromSuperview() }
        let bar = SwipeRegion(frame: NSRect(x: 10, y: 6, width: 230, height: 24))
        bar.kind = .space
        sidebar.kind = .workspace
        sidebar.addSubview(bar)
        window.contentView?.addSubview(sidebar)
        func region(at point: NSPoint) throws -> SwipeRegion? {
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            return SwipeRegion.region(at: event)
        }
        #expect(!bar.visibleRect.equalTo(bar.bounds))
        #expect(try region(at: NSPoint(x: 120, y: 400)) === sidebar)
        #expect(try region(at: NSPoint(x: 120, y: 18)) === bar)
    }

    @Test func surfaceOrderDropsUnknownIdsAndAppendsNewSurfaces() {
        #expect(WorkspaceSurface.ordered("") == WorkspaceSurface.allCases)
        #expect(WorkspaceSurface.ordered("browser,retired,,browser,terminal")
            == [.terminal, .sessions, .board])
        let order = WorkspaceSurface.ordered("")
        #expect(WorkspaceSurface.ordered(WorkspaceSurface.encode(order)) == order)
        #expect(WorkspaceSurface.reordered(order, moving: .sessions, onto: .board) == [.board, .sessions, .terminal])
        #expect(WorkspaceSurface.reordered(order, moving: .terminal, onto: .board) == [.sessions, .terminal, .board])
        #expect(WorkspaceSurface.reordered(order, moving: .board, onto: .board) == order)
    }

    @Test func clampsWidthWithinBounds() {
        #expect(SidebarLayout.clampedWidth(100, totalWidth: 1200) == SidebarLayout.minWidth)
        #expect(SidebarLayout.clampedWidth(320, totalWidth: 1200) == 320)
        #expect(SidebarLayout.clampedWidth(700, totalWidth: 1200) == SidebarLayout.maxWidth)
    }

    @Test func clampsWidthToReserveDetailPaneSpace() {
        // 700 - 360 = 340 max sidebar width in a narrow window.
        #expect(SidebarLayout.clampedWidth(420, totalWidth: 700) == 340)
        // Even in a tiny window, never shrink below minWidth.
        #expect(SidebarLayout.clampedWidth(420, totalWidth: 400) == SidebarLayout.minWidth)
    }

    @Test func fallsBackToDefaultForNonPositiveOrNonFiniteWidth() {
        #expect(SidebarLayout.clampedWidth(0, totalWidth: 1200) == SidebarLayout.defaultWidth)
        #expect(SidebarLayout.clampedWidth(-50, totalWidth: 1200) == SidebarLayout.defaultWidth)
        #expect(SidebarLayout.clampedWidth(.nan, totalWidth: 1200) == SidebarLayout.defaultWidth)
        #expect(SidebarLayout.clampedWidth(.infinity, totalWidth: 1200) == SidebarLayout.defaultWidth)
    }

    @Test func revealEdgeHitZone() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        #expect(SidebarLayout.shouldReveal(at: CGPoint(x: 0, y: 400), in: bounds))
        #expect(SidebarLayout.shouldReveal(at: CGPoint(x: SidebarLayout.revealEdgeWidth, y: 400), in: bounds))
        #expect(!SidebarLayout.shouldReveal(at: CGPoint(x: SidebarLayout.revealEdgeWidth + 1, y: 400), in: bounds))
        #expect(!SidebarLayout.shouldReveal(at: CGPoint(x: -1, y: 400), in: bounds))
        #expect(!SidebarLayout.shouldReveal(at: CGPoint(x: 2, y: 801), in: bounds))
    }

    @Test func revealedZoneIncludesGraceMargin() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let width: CGFloat = 280
        #expect(SidebarLayout.isInsideRevealedZone(at: CGPoint(x: 100, y: 400), in: bounds, sidebarWidth: width))
        #expect(SidebarLayout.isInsideRevealedZone(
            at: CGPoint(x: width + SidebarLayout.hideGraceMargin, y: 400),
            in: bounds,
            sidebarWidth: width
        ))
        #expect(!SidebarLayout.isInsideRevealedZone(
            at: CGPoint(x: width + SidebarLayout.hideGraceMargin + 1, y: 400),
            in: bounds,
            sidebarWidth: width
        ))
        #expect(!SidebarLayout.isInsideRevealedZone(at: CGPoint(x: -1, y: 400), in: bounds, sidebarWidth: width))
    }

    @Test func groupModeSwitchRevealsTheSelectionOnlyWhenTheListIsRebuilt() {
        #expect(SidebarScrollTarget.shouldReveal(unreadFilterOn: false, hasSelection: true))
        // The unread filter keeps its own list across groupings; nothing selected, nothing to reveal.
        #expect(!SidebarScrollTarget.shouldReveal(unreadFilterOn: true, hasSelection: true))
        #expect(!SidebarScrollTarget.shouldReveal(unreadFilterOn: false, hasSelection: false))
    }

    @Test func projectSortMenuNamesItsScopeAndSaysWhyItIsDisabled() {
        #expect(SidebarSortMenu.title == "Sort Within Projects")
        #expect(SidebarSortMenu.toolTip(for: .project) == nil)
        for mode in [SidebarGroupMode.status, .none] {
            let tip = SidebarSortMenu.toolTip(for: mode)
            #expect(tip?.contains("Projects view") == true)
            #expect(tip?.contains(mode.title) == true)
        }
    }

    @Test @MainActor func onlyAStatusViewNobodyPickedBecomesToDo() {
        let scratch = ScratchDefaults("sidebar-status")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        func restored(_ saved: String?) -> SidebarGroupMode? {
            SidebarStore.restoredGroupMode(saved, defaults: defaults)
        }
        #expect(restored(nil) == nil)
        #expect(restored("folders") == .project)
        #expect(restored("todo") == .todo)
        #expect(defaults.string(forKey: SidebarStore.toDoNoteKey) == nil)

        #expect(restored("flat") == .todo)
        #expect(defaults.string(forKey: SidebarStore.toDoNoteKey) == "pending")
        defaults.set("seen", forKey: SidebarStore.toDoNoteKey)
        #expect(restored("flat") == .todo)
        #expect(defaults.string(forKey: SidebarStore.toDoNoteKey) == "seen")

        defaults.set("flat", forKey: "PCodeWorkspaceSidebarLayoutMode")
        #expect(restored("flat") == .status)
    }

    @Test func displayTitlePrefersLiveTitleOverSavedAndHandlesPlaceholders() {
        #expect(SidebarRowFacts.displayTitle(paneTitle: "", savedLabel: nil) == "New session")
        #expect(SidebarRowFacts.displayTitle(paneTitle: "👻", savedLabel: nil) == "New session")
        #expect(SidebarRowFacts.displayTitle(paneTitle: "👻", savedLabel: "Saved title") == "Saved title")
        #expect(SidebarRowFacts.displayTitle(paneTitle: "Renamed title", savedLabel: "Old title") == "Renamed title")
        #expect(SidebarRowFacts.displayTitle(paneTitle: "  Trimmed title  ", savedLabel: nil) == "Trimmed title")
        // Shortening `/rename` to a prefix of the old saved label must take effect immediately.
        #expect(SidebarRowFacts.displayTitle(paneTitle: "Fix auth bug", savedLabel: "Fix auth bug in login flow") == "Fix auth bug")
        // Normalize internal newlines and consecutive whitespace.
        #expect(SidebarRowFacts.displayTitle(paneTitle: "👻", savedLabel: "Line one\n  line   two") == "Line one line two")
        // Keep full saved title when OSC 0 live title is a 120-char truncated prefix of it.
        let full = String(repeating: "a", count: 140)
        let prefix = String(full.prefix(120))
        #expect(SidebarRowFacts.displayTitle(paneTitle: prefix, savedLabel: full) == full)
        let fullWithWhitespace = String(repeating: "a", count: 60) + "\n  " + String(repeating: "b", count: 80)
        let normalizedFull = String(repeating: "a", count: 60) + " " + String(repeating: "b", count: 80)
        let normalizedPrefix = String(normalizedFull.prefix(120))
        #expect(SidebarRowFacts.displayTitle(paneTitle: normalizedPrefix, savedLabel: fullWithWhitespace) == normalizedFull)
    }

    @Test func launcherOffersToCreateMissingProjects() throws {
        let fm = FileManager.default
        let root = Paths.normalize(fm.temporaryDirectory.appendingPathComponent("new-project-\(UUID().uuidString)").path)
        try fm.createDirectory(atPath: root + "/known", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: root) }

        let new = try #require(ProjectSetup.candidate(query: "fresh app", parent: root, listed: []))
        #expect(new.isNew)
        #expect(new.path == root + "/fresh app")
        #expect(ProjectSetup.candidate(query: root + "/fresh", parent: "/", listed: [])?.isNew == true)
        // A folder already there opens; one the list has isn't offered twice.
        let known = try #require(ProjectSetup.candidate(query: "known", parent: root, listed: []))
        #expect(!known.isNew)
        #expect(ProjectSetup.candidate(query: "known", parent: root, listed: [known]) == nil)
        #expect(ProjectSetup.candidate(query: "KNOWN", parent: root, listed: [], known: [known]) == known)
        for bad in ["", " ", ".hidden", "a/b", "git@host:x", root + "/missing/child"] {
            #expect(ProjectSetup.candidate(query: bad, parent: root, listed: []) == nil)
        }
    }

    @Test func newProjectsGoWhereMostProjectsAre() {
        let projects = ["/u/me/p/a", "/u/me/p/b", "/u/me/x/c", "/u/me/.config/d", "/opt/e"]
        #expect(ProjectSetup.defaultParent(projects: projects, preferences: [:], home: "/u/me") == "/u/me/p")
        #expect(ProjectSetup.defaultParent(projects: [], preferences: [:], home: "/u/me") == "/u/me/Projects")
        #expect(ProjectSetup.defaultParent(
            projects: projects, preferences: ["default_projects_dir": "/w"], home: "/u/me") == "/w")
    }

    @Test func projectSetupReadsTheLastLine() throws {
        #expect(try ProjectSetup.outcome(status: 0, output: "hello\n{\"path\": \"/p\"}\n").get() == "")
        #expect(try ProjectSetup.outcome(status: 0, output: "{\"note\": \"n\"}").get() == "n")
        #expect(throws: ProjectSetup.Failure.self) {
            try ProjectSetup.outcome(status: 1, output: "refused\n").get()
        }
    }

    @Test func pathCompleterDetectsAndCompletesTildeAndAbsolutePaths() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("pcode-path-test-\(UUID().uuidString)")
        let pDir = fakeHome.appendingPathComponent("p")
        try fm.createDirectory(at: pDir.appendingPathComponent("pcode"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pDir.appendingPathComponent("pcode-docs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pDir.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pDir.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: pDir.appendingPathComponent("pcode-file.txt"))
        defer { try? fm.removeItem(at: fakeHome) }

        let homePath = Paths.normalize(fakeHome.path)

        #expect(PathCompleter.isPathQuery("~"))
        #expect(PathCompleter.isPathQuery("~/p"))
        #expect(PathCompleter.isPathQuery("/tmp"))
        #expect(!PathCompleter.isPathQuery("pcode"))
        #expect(!PathCompleter.isPathQuery(""))

        // Bare tilde completes to ~/
        let bare = PathCompleter.complete(query: "~", home: homePath, fileManager: fm)
        #expect(bare == .init(completed: "~/", isUnique: true))

        // Unique tilde match preserves ~/ and appends /
        let uniqueTilde = PathCompleter.complete(query: "~/p/al", home: homePath, fileManager: fm)
        #expect(uniqueTilde == .init(completed: "~/p/alpha/", isUnique: true))

        // Unique absolute match preserves absolute path and appends /
        let uniqueAbs = PathCompleter.complete(query: "\(homePath)/p/al", home: homePath, fileManager: fm)
        #expect(uniqueAbs == .init(completed: "\(homePath)/p/alpha/", isUnique: true))

        // Multiple matches complete to longest common prefix (ignoring regular files)
        let lcp = PathCompleter.complete(query: "~/p/pc", home: homePath, fileManager: fm)
        #expect(lcp == .init(completed: "~/p/pcode", isUnique: false))

        // Already at LCP: Tab completes into the currently selected candidate + /
        let drill = PathCompleter.complete(
            query: "~/p/pcode",
            selectedPath: "\(homePath)/p/pcode-docs",
            home: homePath,
            fileManager: fm
        )
        #expect(drill == .init(completed: "~/p/pcode-docs/", isUnique: true))

        // Non-path query with selected candidate drills into ~/.../selected/
        let fromProject = PathCompleter.complete(
            query: "pco",
            selectedPath: "\(homePath)/p/pcode",
            home: homePath,
            fileManager: fm
        )
        #expect(fromProject == .init(completed: "~/p/pcode/", isUnique: true))

        // Hidden directories skipped unless prefix starts with '.'
        let normalSubs = PathCompleter.matchingSubdirectories(in: "\(homePath)/p", prefix: "", fileManager: fm)
        #expect(!normalSubs.contains("\(homePath)/p/.hidden"))
        let hiddenSubs = PathCompleter.matchingSubdirectories(in: "\(homePath)/p", prefix: ".", fileManager: fm)
        #expect(hiddenSubs == ["\(homePath)/p/.hidden"])

        // Directory suggestions put exact match first, followed by matching subdirectories
        let suggestions = PathCompleter.directorySuggestions(for: "~/p/pcode", home: homePath, fileManager: fm)
        #expect(suggestions == ["\(homePath)/p/pcode", "\(homePath)/p/pcode-docs"])

        // Case-insensitive exact match preserves canonical on-disk casing without duplicates
        try fm.createDirectory(at: pDir.appendingPathComponent("MixedCase"), withIntermediateDirectories: true)
        let canonical = PathCompleter.directorySuggestions(for: "~/p/mixedcase", home: homePath, fileManager: fm)
        #expect(canonical == ["\(homePath)/p/MixedCase"])

        // Trailing spaces are preserved when completing spaced directory names
        try fm.createDirectory(at: pDir.appendingPathComponent("My App"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pDir.appendingPathComponent("MyOther"), withIntermediateDirectories: true)
        let spaced = PathCompleter.complete(query: "~/p/My ", home: homePath, fileManager: fm)
        #expect(spaced == .init(completed: "~/p/My App/", isUnique: true))

        // Unexpanded ~user without slash does not probe /~user
        #expect(PathCompleter.split("~nonexistentuserxyz", home: homePath) == nil)
        #expect(PathCompleter.directorySuggestions(for: "~nonexistentuserxyz", home: homePath, fileManager: fm).isEmpty)
    }

    /// A throwaway session root under the temporary directory.
    private struct SessionRoot {
        let url: URL
        let fm = FileManager.default

        init(_ label: String) throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-\(label)-\(UUID().uuidString)")
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }

        func write(
            _ id: String, workspace: String = "/tmp/proj", turns: Int = 1,
            created: String? = nil, updated: String = "2026-11-26T01:00:00+00:00",
            title: String? = nil, status: String? = nil, archivedAt: String? = nil
        ) throws {
            let dir = url.appendingPathComponent(id)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let createdField = created.map { #""created":"\#($0)","# } ?? ""
            let statusField = status.map { #","status":"\#($0)""# } ?? ""
            // pcode writes `null` once a session is restored.
            let archivedField = #","archived_at":"# + (archivedAt.map { #""\#($0)""# } ?? "null")
            let json = """
            {"id":"\(id)","workspace":"\(workspace)",\(createdField)"updated":"\(updated)","title":"\(title ?? id)","turns":\(turns)\(statusField)\(archivedField)}
            """
            try Data(json.utf8).write(to: dir.appendingPathComponent("session.json"))
        }

        func remove() { try? fm.removeItem(at: url) }
    }

    @Test func sessionLoadIncludesZeroTurnLiveHostedAndFailedOrInterruptedSessions() throws {
        let root = try SessionRoot("sessions-test")
        defer { root.remove() }
        // A title alone is activity, so these zero-turn fixtures must be unnamed.
        try root.write("empty-idle", turns: 0, updated: "2026-11-26T01:00:00+00:00", title: "", status: "new")
        try root.write("live-zero-turns", turns: 0, updated: "2026-11-26T02:00:00+00:00", title: "")
        try root.write("failed-turn-1", turns: 0, updated: "2026-11-26T02:30:00+00:00", status: "failed")
        try root.write("crashed-turn-1", turns: 0, updated: "2026-11-26T02:15:00+00:00", status: "running")
        try root.write("completed-new", turns: 2, updated: "2026-11-26T03:00:00+00:00", status: "complete")
        try root.write("live-old", turns: 1, updated: "2026-11-25T01:00:00+00:00")

        let loaded = SessionInfo.load(
            root: root.url, hosted: ["live-zero-turns", "live-old"], cache: SessionInfo.LoadCache())
        // Every session with a turn, a live host, or an unfinished/failed turn 1, newest first; no cap.
        #expect(loaded.map(\.id) == ["completed-new", "failed-turn-1", "crashed-turn-1", "live-zero-turns", "live-old"])
        #expect(loaded.first(where: { $0.id == "failed-turn-1" })?.status == "failed")
    }

    @Test func sessionLoadLeavesArchivedSessionsToTheArchive() throws {
        let root = try SessionRoot("archive-test")
        defer { root.remove() }
        try root.write("listed", turns: 1, updated: "2026-11-26T03:00:00+00:00")
        try root.write(
            "archived-new", turns: 0, updated: "2026-11-26T02:00:00+00:00",
            archivedAt: "2026-11-27T00:00:00.123456+00:00")
        try root.write(
            "archived-hosted", turns: 4, updated: "2026-11-26T01:00:00+00:00",
            archivedAt: "2026-11-27T00:00:00+00:00")
        let cache = SessionInfo.LoadCache()

        let split = SessionInfo.loadSplit(root: root.url, hosted: ["archived-hosted"], cache: cache)

        // Archived ones never reach the sidebar, even with a host or no turns;
        // the archive lists every one of them, newest first.
        #expect(split.listed.map(\.id) == ["listed"])
        #expect(split.archived.map(\.id) == ["archived-new", "archived-hosted"])
        #expect(split.archived.allSatisfy { $0.isArchived })
        #expect(!split.listed[0].isArchived)
        #expect(SessionInfo.load(root: root.url, hosted: [], cache: cache).map(\.id) == ["listed"])

        // Restoring rewrites session.json, so the cache notices.
        try root.write("archived-new", turns: 0, updated: "2026-11-26T02:00:00+00:00", status: "running")
        #expect(SessionInfo.load(root: root.url, hosted: [], cache: cache).map(\.id) == ["listed", "archived-new"])
    }

    @Test func persistedSessionIndexKeepsArchivedState() throws {
        let root = try SessionRoot("archive-index-test")
        defer { root.remove() }
        let index = root.fm.temporaryDirectory.appendingPathComponent("pcode-index-\(UUID().uuidString).json")
        defer { try? root.fm.removeItem(at: index) }
        try root.write("a", archivedAt: "2026-11-27T00:00:00+00:00")
        try root.write("b")
        let first = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        _ = first.infos(root: root.url)
        first.flush()

        let reread = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        let infos = reread.infos(root: root.url)
        #expect(reread.decodes == 0)
        #expect(infos.first { $0.id == "a" }?.archivedAt == "2026-11-27T00:00:00+00:00")
        #expect(infos.first { $0.id == "b" }?.isArchived == false)
    }

    @Test func archivedSessionsFilterAndSubtitle() throws {
        let root = try SessionRoot("archive-sheet-test")
        defer { root.remove() }
        try root.write("abc123", workspace: "/tmp/alpha", title: "Fix login bug", archivedAt: "2026-11-27T00:00:00+00:00")
        try root.write("def456", workspace: "/tmp/beta", title: "Add theme", archivedAt: "2026-11-27T03:00:00+00:00")
        let archived = SessionInfo.loadSplit(root: root.url, hosted: [], cache: SessionInfo.LoadCache()).archived

        #expect(ArchivedSessions.matching(archived, query: "").count == 2)
        #expect(ArchivedSessions.matching(archived, query: "login FIX").map(\.id) == ["abc123"])
        #expect(ArchivedSessions.matching(archived, query: "beta").map(\.id) == ["def456"])
        #expect(ArchivedSessions.matching(archived, query: "def4").map(\.id) == ["def456"])
        #expect(ArchivedSessions.matching(archived, query: "nothing").isEmpty)

        let now = TimeFormat.parseISO8601("2026-11-27T05:00:00+00:00")!
        let alpha = try #require(archived.first { $0.id == "abc123" })
        #expect(ArchivedSessions.subtitle(alpha, now: now) == "alpha · archived 5h ago")
        #expect(SessionCommand.archive.flag == "--archive-session")
        #expect(SessionCommand.unarchive.flag == "--unarchive-session")
        #expect(SessionCommand.delete.flag == "--delete-session")
    }

    @Test func lockProbeDetectsExclusiveFlock() throws {
        let root = try SessionRoot("lock-probe-test")
        defer { root.remove() }
        try root.write("s1", turns: 1, status: "running")
        let lockPath = root.url.appendingPathComponent("s1/.lock").path
        #expect(!SessionInfo.isOpen("s1", root: root.url))

        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(SessionInfo.isOpen("s1", root: root.url))
        #expect(flock(fd, LOCK_UN) == 0)
        #expect(!SessionInfo.isOpen("s1", root: root.url))
    }

    @Test func sessionLoadCacheParsesOnlyChangedFiles() throws {
        let root = try SessionRoot("cache-test")
        defer { root.remove() }
        try root.write("a", title: "A")
        try root.write("b", title: "B")
        // Not sessions: a symlink to one, a symlinked session.json, and a
        // session.json naming another id.
        try root.fm.createSymbolicLink(
            at: root.url.appendingPathComponent("link"), withDestinationURL: root.url.appendingPathComponent("a"))
        try root.write("d")
        try root.fm.removeItem(at: root.url.appendingPathComponent("d/session.json"))
        try root.fm.createSymbolicLink(
            at: root.url.appendingPathComponent("d/session.json"),
            withDestinationURL: root.url.appendingPathComponent("a/session.json"))
        try root.write("c")
        try Data(#"{"id":"other","workspace":"/tmp/proj","updated":"x","turns":1}"#.utf8)
            .write(to: root.url.appendingPathComponent("c/session.json"))
        let cache = SessionInfo.LoadCache()
        func load() -> [String: String] {
            Dictionary(uniqueKeysWithValues: cache.infos(root: root.url).map { ($0.id, $0.label) })
        }

        #expect(load() == ["a": "A", "b": "B"])
        #expect(cache.decodes == 3)
        #expect(load() == ["a": "A", "b": "B"])
        #expect(cache.decodes == 3)  // Nothing changed: nothing parsed, not even the bad one.
        try root.write("b", title: "B renamed")
        #expect(load() == ["a": "A", "b": "B renamed"])
        #expect(cache.decodes == 4)
        try root.fm.removeItem(at: root.url.appendingPathComponent("a"))
        #expect(load() == ["b": "B renamed"])
    }

    @Test func sessionIndexKeepsOneSnapshotAndReplacesDeletedRowsAtEqualCount() throws {
        let root = try SessionRoot("index-replacement")
        defer { root.remove() }
        let index = root.url.appendingPathComponent("session-index.json")
        try root.write("a")
        try root.write("b")
        let cache = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        let first = cache.infos(root: root.url)
        let a = try #require(first.first { $0.id == "a" })
        try root.fm.removeItem(at: root.url.appendingPathComponent("b"))
        try root.write("c")
        let next = cache.infos(root: root.url)
        #expect(next.map(\.id) == ["a", "c"])
        #expect(next.first === a)
        #expect(cache.decodes == 3)
        cache.flush()

        // v8 readers expect the summary fields directly under `summary`, not a wrapper.
        struct DiskIndex: Decodable {
            struct Row: Decodable { let summary: SessionInfo.LoadCache.Summary }
            let rows: [Row]
        }
        let disk = try JSONDecoder().decode(DiskIndex.self, from: Data(contentsOf: index))
        #expect(disk.rows.map(\.summary.id).sorted() == ["a", "c"])
        #expect(MemoryLayout<SessionInfo.LoadCache.Row>.stride < MemoryLayout<SessionInfo.LoadCache.Summary>.stride)
    }

    @Test func persistedSessionIndexRoundTripsAndParsesOnlyChangedFiles() throws {
        let root = try SessionRoot("index-test")
        defer { root.remove() }
        let index = root.fm.temporaryDirectory.appendingPathComponent("pcode-index-\(UUID().uuidString).json")
        defer { try? root.fm.removeItem(at: index) }
        try root.write("a", created: "2026-11-25T10:00:00+00:00", updated: "2026-11-26T01:00:00+00:00", title: "A")
        try root.write("b", created: "2026-11-25T12:00:00.25+00:00", updated: "2026-11-26T02:00:00.5+00:00", title: "B")
        try root.write("zero", turns: 0)
        try root.write("bad")
        try Data("not json".utf8).write(to: root.url.appendingPathComponent("bad/session.json"))

        let first = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        let firstLoad = first.infos(root: root.url)
        first.flush()
        #expect(first.decodes == 4)
        #expect(root.fm.fileExists(atPath: index.path))

        // A second cache (the next launch) reads the index and parses only what changed.
        try root.write("a", updated: "2026-11-26T03:00:00+00:00", title: "A again")
        let second = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        let secondLoad = second.infos(root: root.url)
        #expect(second.decodes == 1)
        #expect(secondLoad.map(\.id) == ["a", "b", "zero"])
        #expect(secondLoad.map(\.label) == ["A again", "B", "zero"])
        // Rows rebuilt from the index match freshly parsed ones, derived fields included.
        #expect(secondLoad.dropFirst() == firstLoad.filter { $0.id != "a" }[...])
        #expect(secondLoad[1].createdDate == TimeFormat.parseISO8601("2026-11-25T12:00:00.25+00:00"))
        #expect(secondLoad[1].updatedDate == TimeFormat.parseISO8601("2026-11-26T02:00:00.5+00:00"))

        // Unchanged since: a third launch parses nothing.
        second.flush()
        let third = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
        #expect(third.infos(root: root.url) == secondLoad)
        #expect(third.decodes == 0)

        // Loading another root neither reads nor writes the index.
        let other = try SessionRoot("index-other")
        defer { other.remove() }
        try other.write("x")
        let before = try Data(contentsOf: index)
        #expect(third.infos(root: other.url).map(\.id) == ["x"])
        third.flush()
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func corruptOrOldSessionIndexIsDiscarded() throws {
        let root = try SessionRoot("index-bad")
        defer { root.remove() }
        let index = root.fm.temporaryDirectory.appendingPathComponent("pcode-index-\(UUID().uuidString).json")
        defer { try? root.fm.removeItem(at: index) }
        try root.write("a", title: "A")

        for contents in [
            "garbage",
            #"{"version":0,"root":"\#(root.url.standardizedFileURL.path)","rows":[]}"#,
            #"{"version":\#(SessionInfo.LoadCache.indexVersion),"root":"/elsewhere","rows":[]}"#,
        ] {
            try Data(contents.utf8).write(to: index)
            let cache = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
            #expect(cache.infos(root: root.url).map(\.label) == ["A"])
            #expect(cache.decodes == 1)
            cache.flush()
            // Rewritten as a current index.
            let next = SessionInfo.LoadCache(indexURL: index, persistingFor: root.url)
            #expect(next.infos(root: root.url).map(\.label) == ["A"])
            #expect(next.decodes == 0)
        }
    }

    private func makeInfo(_ id: String, workspace: String, updated: String) throws -> SessionInfo {
        let json = """
        {"id":"\(id)","workspace":"\(workspace)","updated":"\(updated)","title":"\(id)","turns":1}
        """
        return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    private func makeInfo(_ id: String, workspace: String, created: String) throws -> SessionInfo {
        let json = """
        {"id":"\(id)","workspace":"\(workspace)","created":"\(created)","updated":"\(created)","title":"\(id)","turns":1}
        """
        return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
    }

    @MainActor @Test func stableProjectOrderUsesCreationAcrossHostChangesAndDraftBinding() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = try makeInfo("old", workspace: "/tmp", created: "2026-01-01T00:00:00Z")
        let new = try makeInfo("new", workspace: "/tmp", created: "2026-02-01T00:00:00Z")
        let draft = try makeInfo("draft", workspace: "/tmp", created: "2026-03-01T00:00:00Z")
        let legacy = try makeInfo("legacy", workspace: "/tmp", updated: "2026-04-01T00:00:00Z")
        let host = HostStatus(hostID: "h", pid: 1, sessionID: old.id, state: "working",
            title: "", outcome: "", turns: 2, unseen: true, updated: 2_000_000_000)
        var order = ProjectSessionOrder(defaults: defaults)
        order.bindDraft(try #require(old.createdDate).addingTimeInterval(1), to: draft.id)
        order = ProjectSessionOrder(defaults: defaults)
        let rows: [SidebarRow] = [.hosted(.init(info: old, host: host)), .dormant(draft), .recent(legacy), .recent(new)]
        let stable = order.indices(rows, history: [:], stable: true) { _ in
            Issue.record("Stable order consulted activity")
            return nil
        }
        #expect(stable == [3, 1, 0, 2])
        let recent = order.indices(rows, history: [:], stable: false) { row in
            switch row {
            case .hosted(let session): return session.updatedDate
            case .dormant(let info), .recent(let info): return info.updatedDate
            case .pane: return nil
            }
        }
        #expect(recent == [0, 2, 1, 3])
        let history = Dictionary(uniqueKeysWithValues: [old, new, draft, legacy].map { ($0.id, $0) })
        let page = order.page(history: history, keep: [old.id], pinned: [], limits: [:], defaultLimit: 1)
        #expect(page == [new.id, old.id])
        let read = order.page(history: history, keep: [], pinned: [], limits: [:], defaultLimit: 1)
        #expect(read == page)
    }

    @Test func stablePageSurfacesOldReviewAndExpandsPastAlreadyVisibleWork() throws {
        let rows = try (1...8).map { day in
            try makeInfo("s\(day)", workspace: "/tmp", created: "2026-01-0\(day)T00:00:00Z")
        }
        var order = ProjectSessionOrder()
        let history = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let path = rows[0].normalizedProjectPath
        let first = order.page(history: history, keep: [], pinned: [], limits: [:], defaultLimit: 2)
        #expect(first == ["s7", "s8"])
        let extra: Set<String> = ["s1", "s5", "s6", "s7", "s8"]
        let visible = order.page(history: history, keep: extra, pinned: [], limits: [:], defaultLimit: 2)
        #expect(visible == extra)
        let limit = order.nextLimit(in: path, history: history, visible: visible, pinned: [], pageSize: 2)
        let more = order.page(history: history, keep: extra, pinned: [], limits: [path: limit], defaultLimit: 2)
        #expect(more.subtracting(visible) == ["s4", "s3"])
    }

    @Test func stableForkOrderInheritsPinsButNotNewerChildDates() {
        func layout(stable: Bool, pinned: Bool) -> [String] {
            let items = ["child", "other", "parent"].map { id in
                SidebarForkTree.Item(id: id, sessionID: id, forkedFrom: id == "child" ? "parent" : nil,
                    tier: pinned && id == "child" ? 0 : 1, title: id)
            }
            return SidebarForkTree.layoutNodes(items: items, anchorAtParent: stable).compactMap { node in
                guard case .item(let entry) = node else { return nil }
                return entry.id
            }
        }
        #expect(layout(stable: true, pinned: false) == ["other", "parent", "child"])
        #expect(layout(stable: true, pinned: true) == ["parent", "child", "other"])
        #expect(layout(stable: false, pinned: false) == ["parent", "child", "other"])
    }

    @Test func dormantSessionsAreOpenRowsNotRecents() throws {
        let proj = Paths.normalize("/tmp/dormant-proj")
        let old = try makeInfo("old", workspace: proj, created: "2026-01-01T00:00:00+00:00")
        let new = try makeInfo("new", workspace: proj, created: "2026-02-01T00:00:00+00:00")
        let recent = try makeInfo("recent", workspace: proj, created: "2026-03-01T00:00:00+00:00")
        let groups = ProjectGroupBuilder.groups(
            panes: [], projectPathForPane: { $0.projectPath }, history: [recent, new, old],
            detachedHostStatuses: [:], pinnedFolders: [], hiddenFolders: [proj],
            starredSessionIDs: ["old"], dormant: [old, new])
        // Listed even in a hidden folder, as open panes are.
        let group = try #require(groups.first)
        #expect(group.openRows.map(\.sessionID) == ["old", "new"], "starred first, then newest")
        #expect(group.starredOpenRows.map(\.sessionID) == ["old"])
        #expect(group.recentSessions.map(\.id) == ["recent"])
        #expect(group.activity == .idle)
        #expect(group.unreadCount(["new"]) == 1)
    }

    @Test func hibernatesOnlyAnIdleHiddenPaneWithNothingToLose() throws {
        func decide(
            hiddenFor: TimeInterval = 700, after: TimeInterval = 600, ready: Bool = true,
            activity: SessionPane.Activity = .idle, hostState: String? = "idle",
            work: PaneWork? = PaneWork(), hasShell: Bool = false, turns: Int = 3
        ) -> Bool {
            Workspace.shouldHibernate(
                hiddenFor: hiddenFor, after: after, ready: ready, activity: activity,
                hostState: hostState, work: work, hasShell: hasShell, turns: turns)
        }
        #expect(decide())
        #expect(!decide(after: 0), "0 minutes turns hibernation off")
        #expect(!decide(hiddenFor: 100))
        #expect(!decide(ready: false))
        #expect(!decide(activity: .running))
        #expect(!decide(activity: .failed), "an unseen failure stays live")
        #expect(!decide(hostState: nil), "no host to release")
        #expect(!decide(hostState: "working"))
        #expect(!decide(hasShell: true), "its shell would be killed")
        #expect(!decide(turns: 0), "its host would delete a turnless session")
        #expect(!decide(work: PaneWork(draft: true)), "unsent text")
        #expect(!decide(work: PaneWork(jobs: 1)))
        #expect(!decide(work: PaneWork(asidesReady: 1)))
        #expect(!decide(work: nil), "can't tell what stopping would lose")
        #expect(PaneWork(queued: 1).isQuiet == false, "a native composer's queued prompt")
        #expect(!Workspace.shouldHibernate(
            hiddenFor: 700, after: 600, ready: true, activity: .idle, hostState: "idle",
            work: nil, hasShell: false, turns: 3), "a composer not attached can't tell")
    }

    @Test func quietProjectKeepsItsFolderAndExactCounts() throws {
        let busy = Paths.normalize("/tmp/busy-proj")
        let quiet = Paths.normalize("/tmp/quiet-proj")
        // 300 newer sessions in one project, then three old ones in another.
        var all = try (0..<300).map { i in
            try makeInfo("busy-\(1000 - i)", workspace: busy, updated: "2026-11-26T\(String(format: "%02d", 23 - i / 60)):\(String(format: "%02d", 59 - i % 60)):00+00:00")
        }
        all += try (1...3).map { try makeInfo("quiet-\($0)", workspace: quiet, updated: "2026-01-0\($0)T00:00:00+00:00") }
        all.sort { $0.updated > $1.updated }

        let slice = HistoryStore.slice(all, keep: [], recentLimits: [:], defaultLimit: 5)
        #expect(slice.sessions.count == 8)
        #expect(slice.remaining == [busy: 295])
        let groups = ProjectGroupBuilder.groups(
            panes: [], projectPathForPane: { $0.projectPath }, history: slice.sessions,
            detachedHostStatuses: [:], pinnedFolders: [], hiddenFolders: [],
            remainingRecentCounts: slice.remaining)
        #expect(groups.map(\.path) == [busy, quiet])
        #expect(groups[0].recentSessions.count == 5)
        #expect(groups[0].remainingRecentCount == 295)
        #expect(groups[0].recentCount == 300)
        #expect(groups[1].recentSessions.map(\.id) == ["quiet-3", "quiet-2", "quiet-1"])
        #expect(groups[1].recentCount == 3)
    }

    @Test func globalHistoryPageDoesNotSkipBusyProjectsOrSpendSlotsOnPins() throws {
        let busy = Paths.normalize("/tmp/busy")
        let quiet = Paths.normalize("/tmp/quiet")
        let hidden = Paths.normalize("/tmp/hidden")
        let all = try (0..<100).map { index in
            try makeInfo("r\(index)", workspace: index == 0 ? hidden : (index > 95 ? quiet : busy),
                         updated: "2026-01-01T00:00:00+00:00")
        }
        for size in [12, 62] {
            let slice = HistoryStore.slice(
                all, keep: ["r1"], recentLimits: [:], defaultLimit: 5, pages: [(size, .all)], hidden: [hidden])
            #expect(slice.sessions.filter { $0.normalizedProjectPath == busy }.count == size + 1)
            #expect(slice.remaining[busy] == 94 - size)
            #expect(slice.sessions.last?.id == "r99")
        }
    }

    @Test func firstOlderPageIgnoresNewerRowsOutsideTheSpace() throws {
        let busy = Paths.normalize("/tmp/busy")
        let quiet = Paths.normalize("/tmp/quiet")
        let all = try (0..<210).map { index in
            try makeInfo("r\(index)", workspace: index < 150 ? busy : quiet, updated: "2026-01-01T00:00:00+00:00")
        }
        // An All Projects window shares the slice, but not the scoped window's budget.
        let page = HistoryStore.recentPageSize
        for limit in [page, 2 * page] {
            let slice = HistoryStore.slice(
                all, keep: [], recentLimits: [:], defaultLimit: 5,
                pages: [(page, .all), (limit, .explicit([quiet]))])
            #expect(slice.sessions.filter { $0.normalizedProjectPath == busy }.count == page)
            #expect(slice.sessions.filter { $0.normalizedProjectPath == quiet }.count == min(limit, 60))
            #expect(slice.remaining[quiet, default: 0] == max(60 - limit, 0))
        }
    }

    @Test func showingMoreReslicesFromMemoryWithExactRemaining() throws {
        let proj = Paths.normalize("/tmp/more-proj")
        let all = try (0..<120).map { i in
            try makeInfo(String(format: "s%03d", i), workspace: proj, updated: String(format: "2026-11-26T01:%02d:%02d+00:00", 59 - i / 60, 59 - i % 60))
        }
        // A starred, an open, and a hosted session never count against the limit.
        let keep: Set<String> = ["s000", "s050", "s119"]
        let collapsed = HistoryStore.slice(all, keep: keep, recentLimits: [:], defaultLimit: 5)
        #expect(collapsed.sessions.map(\.id) == ["s000", "s001", "s002", "s003", "s004", "s005", "s050", "s119"])
        #expect(collapsed.remaining == [proj: 112])

        let page = HistoryStore.initialRecentLimit + HistoryStore.recentPageSize
        let expanded = HistoryStore.slice(all, keep: keep, recentLimits: [proj: page], defaultLimit: 5)
        #expect(expanded.sessions.count == page + keep.count)
        #expect(expanded.remaining == [proj: 117 - page])
        let groups = ProjectGroupBuilder.groups(
            panes: [], projectPathForPane: { $0.projectPath }, history: expanded.sessions,
            detachedHostStatuses: [:], pinnedFolders: [], hiddenFolders: [], starredSessionIDs: keep,
            remainingRecentCounts: expanded.remaining)
        #expect(groups[0].unstarredRecentSessions.count == page)
        #expect(groups[0].remainingRecentCount == 117 - page)

        let everything = HistoryStore.slice(all, keep: keep, recentLimits: [proj: page + 100], defaultLimit: 5)
        #expect(everything.sessions.count == 120)
        #expect(everything.remaining.isEmpty)
    }

    @Test func hiddenFolderCountsRemainingOnlyWhenItListsUnstarredSessions() throws {
        let starredOnly = Paths.normalize("/tmp/hidden-starred-only")
        let withHost = Paths.normalize("/tmp/hidden-with-host")
        let all = try (0..<8).map { i in
            try makeInfo("a\(i)", workspace: starredOnly, updated: "2026-11-26T0\(9 - i):00:00+00:00")
        } + (0..<8).map { i in
            try makeInfo("b\(i)", workspace: withHost, updated: "2026-11-25T0\(9 - i):00:00+00:00")
        }
        let host = HostStatus(
            hostID: "h", pid: 1, sessionID: "b0", state: "idle", title: "", outcome: "", turns: 1, unseen: false, updated: 1)
        let keep: Set<String> = ["a3", "b0"]
        let slice = HistoryStore.slice(all, keep: keep, recentLimits: [:], defaultLimit: 5)
        #expect(slice.remaining == [starredOnly: 2, withHost: 2])
        let groups = ProjectGroupBuilder.groups(
            panes: [], projectPathForPane: { $0.projectPath }, history: slice.sessions,
            detachedHostStatuses: ["b0": host], pinnedFolders: [], hiddenFolders: [starredOnly, withHost],
            starredSessionIDs: ["a3"], remainingRecentCounts: slice.remaining, folderOrder: [withHost, starredOnly])
        #expect(groups.map(\.path) == [withHost, starredOnly])
        // A live host shows the hidden folder's recents, and counts the rest.
        #expect(groups[0].recentSessions.count == 5)
        #expect(groups[0].remainingRecentCount == 2)
        // Shown only for its starred session: no others, so nothing to count.
        #expect(groups[1].recentSessions.map(\.id) == ["a3"])
        #expect(groups[1].remainingRecentCount == 0)
        // The live host blocks hiding (and says why); the starred-only one is hidden already.
        #expect(groups.map(\.hideState) == [.blocked(liveCount: 1), .hidden])
        #expect(groups[0].hideState.menuTitle == "Hide Folder (1 session still open)")
    }

    @Test func hideStateIgnoresDormantAndStarredButNotLiveSessions() throws {
        let proj = Paths.normalize("/tmp/hideable")
        let info = try makeInfo("r1", workspace: proj, updated: "2026-11-26T09:00:00+00:00")
        let recents = ProjectGroup(path: proj, openPanes: [], hostedSessions: [], recentSessions: [info])
        #expect(recents.hideState == .available)
        // Hiding trims a starred folder to its starred sessions.
        let starred = ProjectGroup(
            path: proj, openPanes: [], hostedSessions: [], recentSessions: [info], starredSessionIDs: ["r1"])
        #expect(starred.hideState == .available)
        // Hiding closes dormant rows first, so they don't block it, even once hidden.
        let dormant = ProjectGroup(
            path: proj, openPanes: [], dormantSessions: [info], recentSessions: [], isHidden: true)
        #expect(dormant.hideState == .available)
        let host = HostStatus(
            hostID: "h", pid: 1, sessionID: "r1", state: "idle", title: "", outcome: "", turns: 1, unseen: false, updated: 1)
        let live = ProjectGroup(
            path: proj, openPanes: [], hostedSessions: [HostedSession(info: info, host: host)], recentSessions: [])
        #expect(live.hideState == .blocked(liveCount: 1))
        #expect(FolderHideState.blocked(liveCount: 2).menuTitle == "Hide Folder (2 sessions still open)")
        #expect(FolderHideState.available.menuTitle == "Hide Folder")
    }

    @Test func openSessionsExpireWhenUntouched() throws {
        let proj = Paths.normalize("/tmp/expiry")
        let now = try #require(TimeFormat.parseISO8601("2026-12-10T12:00:00+00:00"))
        let day: TimeInterval = 86_400
        func info(_ id: String, daysAgo: Double, status: String = "complete") throws -> SessionInfo {
            let updated = ISO8601DateFormatter().string(from: now.addingTimeInterval(-daysAgo * day))
            let json = """
            {"id":"\(id)","workspace":"\(proj)","updated":"\(updated)","title":"\(id)","turns":1,"status":"\(status)"}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
        func expired(_ infos: [SessionInfo], touched: [String: Date] = [:], unseen: Set<String> = []) -> Set<String> {
            Workspace.expiredOpenIDs(infos, touched: touched, unseen: unseen, now: now)
        }
        // Idle: kept at 2 days, closed at 4; with no touch, the session's own `updated` counts.
        #expect(expired([try info("fresh", daysAgo: 2), try info("stale", daysAgo: 4)]) == ["stale"])
        // A recent touch outweighs an old `updated`.
        #expect(expired([try info("seen", daysAgo: 30)], touched: ["seen": now.addingTimeInterval(-day)]).isEmpty)
        // Unread or left running: kept for two weeks, then closed too.
        #expect(expired([try info("unread", daysAgo: 4)], unseen: ["unread"]).isEmpty)
        #expect(expired([try info("running", daysAgo: 4, status: "running")]).isEmpty)
        #expect(expired([try info("unread", daysAgo: 15)], unseen: ["unread"]) == ["unread"])
        #expect(expired([try info("running", daysAgo: 15, status: "running")]) == ["running"])
    }

    @Test func hostedSessionsSurfaceActivityAndUnseenInProjectGroup() throws {
        let data = Data("""
        {"id":"s1","workspace":"/tmp/proj","updated":"2026-11-26T02:00:00+00:00","title":"Saved Title","turns":0}
        """.utf8)
        let info = try JSONDecoder().decode(SessionInfo.self, from: data)

        let workingHost = HostStatus(
            hostID: "h1", pid: 42, sessionID: "s1", state: "working",
            title: "Live Title", outcome: "", turns: 0, unseen: false, updated: 1_700_000_000)
        let working = HostedSession(info: info, host: workingHost)
        #expect(working.title == "Live Title")
        #expect(working.activity == .running)
        #expect(working.updatedDate == Date(timeIntervalSince1970: 1_700_000_000))

        let workingGroup = ProjectGroup(path: "/tmp/proj", openPanes: [], hostedSessions: [working], recentSessions: [])
        #expect(workingGroup.activity == .running)
        #expect(workingGroup.unreadCount([]) == 0)
        #expect(workingGroup.unreadCount(["s1"]) == 1)

        let failedHost = HostStatus(
            hostID: "h1", pid: 42, sessionID: "s1", state: "idle",
            title: "", outcome: "failed", turns: 1, unseen: true, updated: 0)
        let failed = HostedSession(info: info, host: failedHost)
        #expect(failed.title == "Saved Title")
        #expect(failed.activity == .failed)
        #expect(failed.updatedDate == info.updatedDate)

        let failedGroup = ProjectGroup(path: "/tmp/proj", openPanes: [], hostedSessions: [failed], recentSessions: [])
        #expect(failedGroup.activity == .failed)
        // Hosted unread state is tracked via workspace unseenIDs (so Mark as Read can dismiss it).
        #expect(failedGroup.unreadCount([]) == 0)
        #expect(failedGroup.unreadCount(["s1"]) == 1)

        let startingHost = HostStatus(
            hostID: "h1", pid: 42, sessionID: "s1", state: "starting",
            title: "Booting", outcome: "cancelled", turns: 1, unseen: false, updated: 102)
        let idleGroup = ProjectGroup(
            path: "/tmp/proj", openPanes: [],
            hostedSessions: [HostedSession(info: info, host: startingHost)],
            recentSessions: [])
        #expect(idleGroup.activity == .idle)
    }

    @Test func buildProjectGroupsPreservesNewerRecentsInHiddenFolderWithHostedSession() throws {
        func makeInfo(id: String, workspace: String, updated: String) throws -> SessionInfo {
            let json = """
            {"id":"\(id)","workspace":"\(workspace)","updated":"\(updated)","title":"\(id)","turns":1}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }

        let hiddenPath = Paths.normalize("/tmp/hidden-proj")
        let visiblePath = Paths.normalize("/tmp/visible-proj")
        let newerRecent = try makeInfo(id: "newer-recent", workspace: hiddenPath, updated: "2026-11-26T03:00:00+00:00")
        let hostedOld = try makeInfo(id: "hosted-old", workspace: hiddenPath, updated: "2026-11-26T01:00:00+00:00")
        let olderRecent = try makeInfo(id: "older-recent", workspace: hiddenPath, updated: "2026-11-25T23:00:00+00:00")
        let visibleRecent = try makeInfo(id: "visible-recent", workspace: visiblePath, updated: "2026-11-26T02:00:00+00:00")

        let host = HostStatus(
            hostID: "h1", pid: 42, sessionID: "hosted-old", state: "working",
            title: "Hosted", outcome: "", turns: 0, unseen: false, updated: 100)

        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [newerRecent, visibleRecent, hostedOld, olderRecent],
            detachedHostStatuses: ["hosted-old": host],
            pinnedFolders: [],
            hiddenFolders: [hiddenPath], folderOrder: [hiddenPath, visiblePath])

        #expect(groups.map(\.path) == [hiddenPath, visiblePath])
        #expect(groups[0].hostedSessions.map(\.id) == ["hosted-old"])
        // Both newer and older recents in the hidden folder are preserved because it has a live host.
        #expect(groups[0].recentSessions.map(\.id) == ["newer-recent", "older-recent"])
        #expect(groups[1].recentSessions.map(\.id) == ["visible-recent"])
    }

    @Test func clampsFolderHeightWithinBounds() {
        #expect(SidebarLayout.clampedFolderHeight(10) == SidebarLayout.minFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(180) == 180)
        #expect(SidebarLayout.clampedFolderHeight(5000) == SidebarLayout.maxFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(0) == SidebarLayout.minFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(.nan) == SidebarLayout.minFolderHeight)
        // Explicit maxHeight caps at content height and never expands a tiny folder past its content.
        #expect(SidebarLayout.clampedFolderHeight(300, maxHeight: 150) == 150)
        #expect(SidebarLayout.clampedFolderHeight(100, maxHeight: 28) == 28)
        #expect(SidebarLayout.clampedFolderHeight(10, maxHeight: 28) == 28)
        #expect(SidebarLayout.clampedFolderHeight(.infinity, maxHeight: 150) == SidebarLayout.minFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(-20, maxHeight: 150) == SidebarLayout.minFolderHeight)
        // Invalid maxHeight falls back to maxFolderHeight.
        #expect(SidebarLayout.clampedFolderHeight(5000, maxHeight: 0) == SidebarLayout.maxFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(5000, maxHeight: -10) == SidebarLayout.maxFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(5000, maxHeight: .nan) == SidebarLayout.maxFolderHeight)
        #expect(SidebarLayout.clampedFolderHeight(5000, maxHeight: .infinity) == SidebarLayout.maxFolderHeight)
        // Tall folder caps round-trip identically on startup reload (without maxHeight).
        let tall = SidebarLayout.clampedFolderHeight(1900, maxHeight: 2200)
        #expect(tall == 1900)
        #expect(SidebarLayout.clampedFolderHeight(tall) == 1900)
        // Even an extreme maxHeight stays bounded by maxFolderHeight for storage consistency.
        #expect(SidebarLayout.clampedFolderHeight(5000, maxHeight: 6000) == SidebarLayout.maxFolderHeight)
    }

    @Test func effectiveFolderHeightNeverExceedsContentAndAutoShrinks() {
        // Overflowing content stays capped at customHeight.
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: 300, contentHeight: 560) == 300)
        // Collapsing a subsection (e.g. forks) shrinks content below customHeight: auto-shrinks with no empty space.
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: 300, contentHeight: 180) == 180)
        // Single-row content shorter than minFolderHeight never inflates to minFolderHeight.
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: 300, contentHeight: 28) == 28)
        // Tiny customHeight still respects minFolderHeight when content is taller.
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: 10, contentHeight: 200) == SidebarLayout.minFolderHeight)
        // Before the first layout pass measures contentHeight (0), fall back to the clamped customHeight.
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: 300, contentHeight: 0) == 300)
        #expect(SidebarLayout.effectiveFolderHeight(customHeight: .nan, contentHeight: 200) == SidebarLayout.minFolderHeight)
    }

    @Test func resolvedFolderResizeCapsAtContentAndSnapsToAutoFit() {
        // Short or invalid folders cannot be resized.
        #expect(!SidebarLayout.canResizeFolder(contentHeight: 0))
        #expect(!SidebarLayout.canResizeFolder(contentHeight: -10))
        #expect(!SidebarLayout.canResizeFolder(contentHeight: .nan))
        #expect(!SidebarLayout.canResizeFolder(contentHeight: .infinity))
        #expect(!SidebarLayout.canResizeFolder(contentHeight: 28))
        #expect(!SidebarLayout.canResizeFolder(contentHeight: SidebarLayout.minFolderHeight + SidebarLayout.folderAutoFitSnapTolerance))
        #expect(SidebarLayout.canResizeFolder(contentHeight: SidebarLayout.minFolderHeight + SidebarLayout.folderAutoFitSnapTolerance + 0.1))
        #expect(SidebarLayout.canResizeFolder(contentHeight: 54))

        // Dragging inside the valid range sets a custom height.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 180, contentHeight: 300) == .custom(180))
        // Dragging below minimum or non-finite proposed clamps to minFolderHeight.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 10, contentHeight: 300) == .custom(SidebarLayout.minFolderHeight))
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: -50, contentHeight: 300) == .custom(SidebarLayout.minFolderHeight))
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: .nan, contentHeight: 300) == .custom(SidebarLayout.minFolderHeight))
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: .infinity, contentHeight: 300) == .custom(SidebarLayout.minFolderHeight))
        // Dragging within snap tolerance of, or past, full content height snaps back to auto-fit.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 296, contentHeight: 300) == .autoFit)
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 300, contentHeight: 300) == .autoFit)
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 500, contentHeight: 300) == .autoFit)
        // Just outside the snap tolerance stays custom.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 295, contentHeight: 300) == .custom(295))
        // Non-resizable tiny folder always resolves to auto-fit.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 100, contentHeight: 28) == .autoFit)
        // Unmeasured or non-finite contentHeight falls back to clamped custom height.
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 180, contentHeight: 0) == .custom(180))
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 180, contentHeight: .nan) == .custom(180))
        #expect(SidebarLayout.resolvedFolderResize(proposedHeight: 180, contentHeight: .infinity) == .custom(180))
    }

    @Test func folderResizeCursorDirectionReflectsAvailableRange() {
        // Full height (auto-fit or auto-shrunk): can only drag up to shrink.
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 300, contentHeight: 300) == .upOnly)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 299.6, contentHeight: 300) == .upOnly)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 320, contentHeight: 300) == .upOnly)
        // Minimum height: can only drag down to expand.
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: SidebarLayout.minFolderHeight, contentHeight: 300) == .downOnly)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: SidebarLayout.minFolderHeight + 0.4, contentHeight: 300) == .downOnly)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 20, contentHeight: 300) == .downOnly)
        // Mid-range (outside 0.5pt boundary tolerance): can drag either direction.
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 180, contentHeight: 300) == .both)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: SidebarLayout.minFolderHeight + 0.6, contentHeight: 300) == .both)
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 299.4, contentHeight: 300) == .both)
        // Non-resizable folder falls back to .both (handle is unmounted anyway).
        #expect(SidebarLayout.folderResizeCursorDirection(visibleHeight: 28, contentHeight: 28) == .both)
    }

    @Test func scrolledFolderFadesOnlyEdgesWithRowsPastThem() {
        func fades(minY: CGFloat, height: CGFloat, viewport: CGFloat = 200) -> SidebarLayout.EdgeFades {
            SidebarLayout.edgeFades(
                contentFrame: CGRect(x: 0, y: minY, width: 200, height: height), viewportHeight: viewport)
        }
        // At the top with more below: only the bottom fades.
        #expect(fades(minY: 0, height: 400) == .init(top: false, bottom: true))
        // Mid-scroll: both.
        #expect(fades(minY: -100, height: 400) == .init(top: true, bottom: true))
        // Scrolled to the end: only the top.
        #expect(fades(minY: -200, height: 400) == .init(top: true, bottom: false))
        // Everything fits: neither.
        #expect(fades(minY: 0, height: 150) == .init(top: false, bottom: false))
        // Same rows, section dragged taller until they fit: the bottom fade goes.
        #expect(fades(minY: 0, height: 400, viewport: 420) == .init(top: false, bottom: false))
        // Known contentHeight that fits clears fades immediately even before scroll frame catches up.
        #expect(SidebarLayout.edgeFades(
            contentFrame: CGRect(x: 0, y: 0, width: 200, height: 400),
            contentHeight: 180,
            viewportHeight: 180
        ) == .init(top: false, bottom: false))
        // Initial frame entering ScrollView before preference fires still fades bottom when overflowing.
        #expect(SidebarLayout.edgeFades(
            contentFrame: .zero,
            contentHeight: 400,
            viewportHeight: 200
        ) == .init(top: false, bottom: true))
        // Auto-shrunk folder expanding back into overflow immediately fades bottom before preference catches up.
        #expect(SidebarLayout.edgeFades(
            contentFrame: CGRect(x: 0, y: 0, width: 200, height: 120),
            contentHeight: 400,
            viewportHeight: 200
        ) == .init(top: false, bottom: true))
        // Scrolled to the very bottom with matching contentHeight keeps bottom fade off.
        #expect(SidebarLayout.edgeFades(
            contentFrame: CGRect(x: 0, y: -200, width: 200, height: 400),
            contentHeight: 400,
            viewportHeight: 200
        ) == .init(top: true, bottom: false))
    }

    @Test func sessionSubtitleOmitsWorktreeAndCombinesFolderAndRelativeTime() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let fourHoursAgo = now.addingTimeInterval(-4 * 3600)
        #expect(SidebarRowList.sessionSubtitle(worktreeName: nil, updatedDate: fourHoursAgo, now: now) == "4h")
        #expect(SidebarRowList.sessionSubtitle(worktreeName: "pcode-83bba31a", updatedDate: fourHoursAgo, now: now) == "4h")
        #expect(SidebarRowList.sessionSubtitle(folderName: "pcode", worktreeName: "fix-ui", updatedDate: fourHoursAgo, now: now) == "pcode · 4h")
        #expect(SidebarRowList.sessionSubtitle(worktreeName: "fix-ui", updatedDate: nil, now: now) == nil)
        #expect(SidebarRowList.sessionSubtitle(worktreeName: nil, updatedDate: nil, now: now) == nil)
    }

    @Test func buildProjectGroupsFloatsStarredToTopOfFolderAndSortsHostedByLastActive() throws {
        func makeInfo(id: String, workspace: String, updated: String) throws -> SessionInfo {
            let json = """
            {"id":"\(id)","workspace":"\(workspace)","updated":"\(updated)","title":"\(id)","turns":1}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }

        let proj = Paths.normalize("/tmp/star-proj")
        let hiddenProj = Paths.normalize("/tmp/hidden-star-proj")

        let recentNew = try makeInfo(id: "recent-new", workspace: proj, updated: "2026-11-26T05:00:00+00:00")
        let recentOldStarred = try makeInfo(id: "recent-old-starred", workspace: proj, updated: "2026-11-25T01:00:00+00:00")
        let hostedOlder = try makeInfo(id: "hosted-older", workspace: proj, updated: "2026-11-26T01:00:00+00:00")
        let hostedNewer = try makeInfo(id: "hosted-newer", workspace: proj, updated: "2026-11-26T04:00:00+00:00")
        let hostedStarred = try makeInfo(id: "hosted-starred", workspace: proj, updated: "2026-11-25T02:00:00+00:00")
        let hiddenStarred = try makeInfo(id: "hidden-starred", workspace: hiddenProj, updated: "2026-11-25T03:00:00+00:00")

        let hosts: [String: HostStatus] = [
            "hosted-older": HostStatus(hostID: "h1", pid: 1, sessionID: "hosted-older", state: "idle", title: "", outcome: "", turns: 1, unseen: false, updated: 100),
            "hosted-newer": HostStatus(hostID: "h2", pid: 2, sessionID: "hosted-newer", state: "working", title: "", outcome: "", turns: 1, unseen: false, updated: 300),
            "hosted-starred": HostStatus(hostID: "h3", pid: 3, sessionID: "hosted-starred", state: "idle", title: "", outcome: "failed", turns: 1, unseen: true, updated: 50),
        ]

        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [recentNew, hostedNewer, hostedOlder, hiddenStarred, hostedStarred, recentOldStarred],
            detachedHostStatuses: hosts,
            pinnedFolders: [],
            hiddenFolders: [hiddenProj],
            starredSessionIDs: ["recent-old-starred", "hosted-starred", "hidden-starred"])

        #expect(groups.map(\.path) == [proj, hiddenProj])
        // Starred hosted floats first; remaining hosted sorted by updated descending.
        #expect(groups[0].hostedSessions.map(\.id) == ["hosted-starred", "hosted-newer", "hosted-older"])
        #expect(groups[0].starredHostedSessions.map(\.id) == ["hosted-starred"])
        #expect(groups[0].unstarredHostedSessions.map(\.id) == ["hosted-newer", "hosted-older"])
        // Starred recent floats first even though it is older.
        #expect(groups[0].recentSessions.map(\.id) == ["recent-old-starred", "recent-new"])
        #expect(groups[0].starredRecentSessions.map(\.id) == ["recent-old-starred"])
        #expect(groups[0].unstarredRecentSessions.map(\.id) == ["recent-new"])
        // Folder status flags surface running, failed, and unseen simultaneously.
        #expect(groups[0].hasRunning)
        #expect(groups[0].hasFailed)
        #expect(groups[0].unreadCount(["hosted-starred"]) == 1)
        // Hidden folder stays visible because it contains a starred session.
        #expect(groups[1].starredRecentSessions.map(\.id) == ["hidden-starred"])
    }

    @Test func openPaneSortDateUsesSessionCreationTimeAndIgnoresLaterUpdates() throws {
        let paneOpenedAt = Date(timeIntervalSince1970: 1_800_000_000)

        // Brand-new pane with no saved session yet uses the pane's open time.
        #expect(SessionPane.sortDate(saved: nil, createdAt: paneOpenedAt) == paneOpenedAt)

        // Saved session with `created` stays anchored to creation time even after newer responses.
        let created = "2026-11-20T08:00:00+00:00"
        let infoWithCreated = try JSONDecoder().decode(
            SessionInfo.self,
            from: Data("""
            {"id":"s1","workspace":"/tmp/proj","created":"\(created)","updated":"2026-11-26T20:00:00+00:00","title":"Old","turns":12}
            """.utf8)
        )
        #expect(SessionPane.sortDate(saved: infoWithCreated, createdAt: paneOpenedAt) == TimeFormat.parseISO8601(created))

        // Saved session missing `created` falls back to pane open time rather than bouncing on `updated`.
        let infoWithoutCreated = try makeInfo("s2", workspace: "/tmp/proj", updated: "2026-11-26T21:00:00+00:00")
        #expect(SessionPane.sortDate(saved: infoWithoutCreated, createdAt: paneOpenedAt) == paneOpenedAt)
    }

    // MARK: Blank panes

    @Test func newSessionReusesTheBlankPaneInTheSameDirectory() {
        let candidates = [
            BlankPane.Candidate(directory: "/tmp/a", isBlank: false),
            BlankPane.Candidate(directory: "/tmp/b", isBlank: true, hasDraft: true),
            BlankPane.Candidate(directory: "/tmp/a/", isBlank: true),
        ]
        #expect(BlankPane.reusableIndex(in: candidates, directory: "/tmp/a") == 2)
        #expect(BlankPane.reusableIndex(in: candidates, directory: "/tmp/b") == 1)
        // `/new PROMPT` (`allowDraft: false`) never hijacks a blank pane holding a draft.
        #expect(BlankPane.reusableIndex(in: candidates, directory: "/tmp/b", allowDraft: false) == nil)
        #expect(BlankPane.reusableIndex(in: candidates, directory: "/tmp/a", allowDraft: false) == 2)
        // A pane that has had something sent from it is a session: never reused.
        #expect(BlankPane.reusableIndex(in: Array(candidates.prefix(1)), directory: "/tmp/a") == nil)
        #expect(BlankPane.reusableIndex(in: candidates, directory: "/tmp/c") == nil)
        #expect(BlankPane.reusableIndex(in: [], directory: "/tmp/a") == nil)
    }

    @Test func onlyAnUntouchedBlankPaneIsDiscardedOnDeselect() {
        #expect(BlankPane.shouldDiscardOnDeselect(isBlank: true, hasDraft: false, restarting: false))
        #expect(!BlankPane.shouldDiscardOnDeselect(isBlank: true, hasDraft: true, restarting: false))
        #expect(!BlankPane.shouldDiscardOnDeselect(isBlank: true, hasDraft: false, hasShell: true, restarting: false))
        #expect(!BlankPane.shouldDiscardOnDeselect(isBlank: false, hasDraft: false, restarting: false))
        #expect(!BlankPane.shouldDiscardOnDeselect(isBlank: true, hasDraft: false, restarting: true))
    }

    @Test func emptyPaneListsTheProjectsNewestClosedSessions() throws {
        func info(_ id: String, workspace: String, updated: String, turns: Int = 1, project: String? = nil) throws -> SessionInfo {
            let projectField = project.map { #","project":"\#($0)""# } ?? ""
            let json = """
            {"id":"\(id)","workspace":"\(workspace)","updated":"\(updated)","title":"\(turns == 0 ? "" : id)","turns":\(turns)\(projectField)}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
        let history = [
            try info("old", workspace: "/tmp/p", updated: "2026-11-01T00:00:00+00:00"),
            try info("newest", workspace: "/tmp/p", updated: "2026-11-28T00:00:00+00:00"),
            try info("open", workspace: "/tmp/p", updated: "2026-11-27T00:00:00+00:00"),
            try info("other-project", workspace: "/tmp/q", updated: "2026-11-27T00:00:00+00:00"),
            try info("in-worktree", workspace: "/tmp/p/.worktrees/x", updated: "2026-11-26T00:00:00+00:00", project: "/tmp/p"),
            try info("empty", workspace: "/tmp/p", updated: "2026-11-28T12:00:00+00:00", turns: 0),
            try info("mid", workspace: "/tmp/p", updated: "2026-11-20T00:00:00+00:00"),
            try info("older", workspace: "/tmp/p", updated: "2026-10-01T00:00:00+00:00"),
        ]
        let recents = BlankPane.recentSessions(history, project: "/tmp/p/", openIDs: ["open"])
        #expect(recents.map(\.id) == ["newest", "in-worktree", "mid", "old"])
        #expect(BlankPane.recentSessions(history, project: "/tmp/none", openIDs: []).isEmpty)
        #expect(BlankPane.recentSessions(history, project: "/tmp/p", openIDs: [], limit: 1).map(\.id) == ["newest"])
    }

    @Test func projectGroupBubblesWaitingAndDiskFailedAcrossDormantAndRecentRows() throws {
        let proj = Paths.normalize("/tmp/status-proj")
        let failedRecent = try JSONDecoder().decode(
            SessionInfo.self,
            from: Data("""
            {"id":"r1","workspace":"\(proj)","updated":"2026-11-26T02:00:00+00:00","turns":2,"status":"failed"}
            """.utf8))
        let waitingHost = HostStatus(
            hostID: "hw1", pid: 99, sessionID: "h1", state: "working",
            title: "Needs approval", outcome: "", turns: 1, unseen: false, updated: 100, waitingForUser: true)
        let hostedInfo = try JSONDecoder().decode(
            SessionInfo.self,
            from: Data("""
            {"id":"h1","workspace":"\(proj)","updated":"2026-11-26T03:00:00+00:00","turns":1,"status":"running"}
            """.utf8))

        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [hostedInfo, failedRecent],
            detachedHostStatuses: ["h1": waitingHost],
            pinnedFolders: [],
            hiddenFolders: [])
        let group = try #require(groups.first)
        #expect(group.hasWaiting)
        #expect(group.hasFailed)
        #expect(group.activity == .waiting)

        // When the recent failure is acknowledged via rowActivities, hasFailed clears.
        let ackGroups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [failedRecent],
            detachedHostStatuses: [:],
            pinnedFolders: [],
            hiddenFolders: [],
            activityForRow: { _ in .idle })
        #expect(ackGroups[0].hasFailed == false)
        // A recent-only folder (even with a failed session) is inactive, not live.
        #expect(ackGroups[0].isActive == false)
        #expect(group.isActive == true)
        let quiet = ackGroups[0]
        #expect(!quiet.hasWorkspaceContent(unseen: [], needsReview: { _ in false }))
        #expect(quiet.hasWorkspaceContent(unseen: [failedRecent.id], needsReview: { _ in false }))
        #expect(quiet.hasWorkspaceContent(unseen: [], needsReview: { $0 == failedRecent.id }))
        #expect(group.hasWorkspaceContent(unseen: [], needsReview: { _ in false }))
    }

    // MARK: Folder ordering & drag-to-reorder

    @Test func buildProjectGroupsKeepsDraggedOrderAcrossHostTransitions() throws {
        let projA = Paths.normalize("/tmp/order-a")
        let projB = Paths.normalize("/tmp/order-b")
        let projC = Paths.normalize("/tmp/order-c")
        let projD = Paths.normalize("/tmp/order-d")
        let projE = Paths.normalize("/tmp/order-e")

        let aDormant = try makeInfo("a1", workspace: projA, updated: "2026-11-26T01:00:00+00:00")
        let bHosted = try makeInfo("b1", workspace: projB, updated: "2026-11-26T05:00:00+00:00")
        let cRecent = try makeInfo("c1", workspace: projC, updated: "2026-11-26T02:00:00+00:00")
        let dRecent = try makeInfo("d1", workspace: projD, updated: "2026-11-26T06:00:00+00:00")

        let bHost = HostStatus(
            hostID: "hb", pid: 10, sessionID: "b1", state: "working",
            title: "Busy", outcome: "", turns: 3, unseen: true, updated: 999)

        // Initial discovery does not prioritize a working host or a dormant pane.
        let discovered = ProjectGroupBuilder.folderCandidates(
            panes: [], projectPathForPane: { $0.projectPath },
            history: [dRecent, bHosted, cRecent, aDormant], detachedHostStatuses: ["b1": bHost],
            pinnedFolders: [projE], hiddenFolders: [], dormant: [aDormant])
        #expect(discovered == [projE, projD, projB, projC, projA])
        #expect(FolderOrdering.orderedPaths(candidates: discovered, savedOrder: [projC, projA])
            == [projC, projA, projE, projD, projB])

        // Drag a recent-only project before a hosted one.
        let original = [projB, projA, projD, projE, projC]
        let saved = FolderOrdering.move(
            projC, relativeTo: projB, edge: .before, in: original, visiblePaths: original)
        #expect(saved == [projC, projB, projA, projD, projE])
        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [dRecent, bHosted, cRecent, aDormant],
            detachedHostStatuses: ["b1": bHost],
            pinnedFolders: [projE],
            hiddenFolders: [],
            dormant: [aDormant],
            folderOrder: saved)

        #expect(groups.map(\.path) == saved)
        #expect(groups.map(\.isActive) == [false, true, true, false, false])

        // D gets a host while B's host stops. Neither folder moves.
        let dHost = HostStatus(
            hostID: "hd", pid: 11, sessionID: "d1", state: "idle",
            title: "D", outcome: "", turns: 1, unseen: false, updated: 1000)
        let afterTransition = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [dRecent, bHosted, cRecent, aDormant],
            detachedHostStatuses: ["d1": dHost],
            pinnedFolders: [projE],
            hiddenFolders: [],
            dormant: [aDormant],
            folderOrder: saved)

        #expect(afterTransition.map(\.path) == saved)
        #expect(afterTransition.map(\.isActive) == [false, false, true, true, false])
    }

    @Test func folderOrderingMigratesLegacySlotsOnlyOnce() throws {
        let suite = "pcode-folder-order-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = Paths.normalize("/tmp/a")
        let b = Paths.normalize("/tmp/b")
        let c = Paths.normalize("/tmp/c")
        defaults.set([b, a], forKey: "PCodeWorkspaceActiveFolderOrder")
        defaults.set([a, c, b], forKey: "PCodeWorkspaceInactiveFolderOrder")
        // Only A is live. B belongs in its remembered inactive slot after C.
        #expect(FolderOrdering.load(in: defaults, activePaths: [a]) == [a, c, b])
        #expect(FolderOrdering.load(in: defaults, activePaths: [b]) == [a, c, b])
        #expect(defaults.stringArray(forKey: FolderOrdering.orderKey) == [a, c, b])

        defaults.set([c, a, b], forKey: FolderOrdering.orderKey)
        #expect(FolderOrdering.load(in: defaults) == [c, a, b])
        defaults.set([String](), forKey: FolderOrdering.orderKey)
        #expect(FolderOrdering.load(in: defaults).isEmpty)
    }

    @Test func folderOrderingMovePreservesRememberedHiddenEntries() {
        let a = Paths.normalize("/tmp/mv-a")
        let b = Paths.normalize("/tmp/mv-b")
        let c = Paths.normalize("/tmp/mv-c")
        let hiddenX = Paths.normalize("/tmp/mv-x")
        let hiddenY = Paths.normalize("/tmp/mv-y")

        let visible = [a, b, c]
        let saved = [hiddenX, a, hiddenY, b, c]

        // No-op drops: self, before immediate next, after immediate previous.
        #expect(!FolderOrdering.wouldChangeVisibleOrder(moving: a, target: a, edge: .before, visiblePaths: visible))
        #expect(!FolderOrdering.wouldChangeVisibleOrder(moving: a, target: b, edge: .before, visiblePaths: visible))
        #expect(!FolderOrdering.wouldChangeVisibleOrder(moving: b, target: a, edge: .after, visiblePaths: visible))

        // Valid moves.
        #expect(FolderOrdering.wouldChangeVisibleOrder(moving: c, target: a, edge: .before, visiblePaths: visible))
        #expect(FolderOrdering.wouldChangeVisibleOrder(moving: a, target: b, edge: .after, visiblePaths: visible))
        #expect(FolderOrdering.wouldChangeVisibleOrder(moving: a, target: c, edge: .after, visiblePaths: visible))

        // Drag `c` before `a`: visible becomes [c, a, b], hiddenX and hiddenY stay intact.
        let movedTop = FolderOrdering.move(c, relativeTo: a, edge: .before, in: saved, visiblePaths: visible)
        #expect(movedTop == [hiddenX, c, a, hiddenY, b])
        #expect(FolderOrdering.orderedPaths(candidates: visible, savedOrder: movedTop) == [c, a, b])

        // Drag `a` after `b`: visible becomes [b, a, c].
        let movedMid = FolderOrdering.move(a, relativeTo: b, edge: .after, in: saved, visiblePaths: visible)
        #expect(movedMid == [hiddenX, hiddenY, b, a, c])
        #expect(FolderOrdering.orderedPaths(candidates: visible, savedOrder: movedMid) == [b, a, c])

        // Drag `a` after `c`: visible becomes [b, c, a].
        let movedEnd = FolderOrdering.move(a, relativeTo: c, edge: .after, in: saved, visiblePaths: visible)
        #expect(movedEnd == [hiddenX, hiddenY, b, c, a])
        #expect(FolderOrdering.orderedPaths(candidates: visible, savedOrder: movedEnd) == [b, c, a])
    }

    @Test func folderDropTakesTargetSlotRegardlessOfExpandedHeight() {
        let paths = ["/a", "/b", "/c"]
        func edge(_ moving: String, _ target: String) -> FolderDropEdge? {
            FolderOrdering.dropEdge(moving: moving, target: target, sectionPaths: paths)
        }
        #expect(edge("/a", "/b") == .after)
        #expect(edge("/c", "/b") == .before)
        #expect(edge("/a", "/c") == .after)
        #expect(edge("/c", "/a") == .before)
        #expect(edge("/a", "/a") == nil)
        #expect(edge("/other", "/b") == nil)
        #expect(edge("/b", "/other") == nil)
    }

    // MARK: - Conveyor-belt status grouping

    private func makeGroupCandidate(
        _ id: String,
        sessionID: String? = nil,
        forkedFrom: String? = nil,
        isDraft: Bool = false,
        isStarred: Bool = false,
        activity: SessionPane.Activity = .idle,
        runningCommands: Int = 0,
        workStatus: WorkSnapshot.Status? = nil,
        isUnread: Bool = false,
        waitingSince: Date? = nil,
        finishedAt: Date? = nil,
        runningSince: Date? = nil,
        recencyDate: Date? = nil,
        createdDate: Date? = nil
    ) -> SidebarGrouping.Candidate<String> {
        SidebarGrouping.Candidate(
            id: id,
            key: "s:\(id)",
            sessionID: sessionID ?? id,
            forkedFrom: forkedFrom,
            isDraft: isDraft,
            isStarred: isStarred,
            activity: activity,
            runningCommands: runningCommands,
            workStatus: workStatus,
            isUnread: isUnread,
            waitingSince: waitingSince,
            finishedAt: finishedAt,
            runningSince: runningSince,
            recencyDate: recencyDate,
            createdDate: createdDate
        )
    }

    @Test func statusGroupingOrdersConveyorBeltSectionsAndQueues() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        let t4 = Date(timeIntervalSince1970: 400)

        let candidates = [
            makeGroupCandidate("old-idle", recencyDate: t1),
            makeGroupCandidate("run-late", activity: .running, runningSince: t3),
            makeGroupCandidate("unread-new", isUnread: true, finishedAt: t4),
            makeGroupCandidate("star-old", isStarred: true, recencyDate: t1, createdDate: t2),
            makeGroupCandidate("wait-late", activity: .waiting, waitingSince: t2),
            makeGroupCandidate("draft", isDraft: true),
            makeGroupCandidate("failed-mid", activity: .failed, finishedAt: t2),
            makeGroupCandidate("run-early", activity: .running, runningSince: t1),
            makeGroupCandidate("star-new", isStarred: true, recencyDate: t3, createdDate: t3),
            makeGroupCandidate("star-run", isStarred: true, activity: .running, runningSince: t1, createdDate: t1),
            makeGroupCandidate("wait-early", activity: .waiting, waitingSince: t1),
            makeGroupCandidate("unread-old", isUnread: true, finishedAt: t1),
            makeGroupCandidate("new-idle", recencyDate: t4),
            makeGroupCandidate("unread-nodate", isUnread: true, finishedAt: nil),
        ]

        let sections = SidebarGrouping.sections(candidates)
        #expect(sections == [
            .init(kind: .drafts, ids: ["draft"]),
            // Pinned rows sit above Inbox whatever their status, oldest created first.
            .init(kind: .pinned, ids: ["star-run", "star-old", "star-new"]),
            .init(kind: .needsYou, ids: ["wait-early", "wait-late", "failed-mid", "unread-new", "unread-old", "unread-nodate"]),
            .init(kind: .running, ids: ["run-early", "run-late"]),
            .init(kind: .inactive, ids: ["new-idle", "old-idle"]),
        ])
    }

    @Test func idleRowsWaitingOnCommandsGroupWithRunningOnes() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let rows = [
            makeGroupCandidate("idle", recencyDate: t1),
            makeGroupCandidate("commands", runningCommands: 1, isUnread: true, finishedAt: t1),
            makeGroupCandidate("turn", activity: .running, runningSince: t2),
            makeGroupCandidate("review", runningCommands: 1, workStatus: .review, finishedAt: t1),
            makeGroupCandidate("asks", activity: .waiting, runningCommands: 1, waitingSince: t1),
        ]
        #expect(SidebarGrouping.flatSections(rows).map(\.ids) == [
            ["asks", "review"], ["commands", "turn"], ["idle"],
        ])
        #expect(SidebarGrouping.sections(rows).map(\.ids) == [
            ["asks", "review"], ["commands", "turn"], ["idle"],
        ])
        #expect(!SidebarRowLayout.showsUnreadDot(activity: .idle, unread: true, runningCommands: 1))
    }

    @Test func anOpenReplyMovesToReadInStatusAndKeepsItsPlaceInProjects() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)

        let sticky = SidebarGrouping.sticky(
            forSelectedKey: "s:mid",
            isDraft: false,
            activity: .idle,
            waitingSince: nil,
            finishedAt: t2, isUnread: true
        )
        let rows = [
            makeGroupCandidate("early", isUnread: true, finishedAt: t1),
            makeGroupCandidate("mid", isUnread: false, finishedAt: t2, recencyDate: t2),
            makeGroupCandidate("late", isUnread: true, finishedAt: t3),
            makeGroupCandidate("idle", recencyDate: t1),
        ]
        let flat = SidebarGrouping.flatSections(rows, sticky: sticky)
        #expect(flat.map(\.kind) == [.unread, .read])
        #expect(flat.map(\.liveCount) == [2, 2])
        #expect(flat.map(\.ids) == [["late", "early"], ["mid", "idle"]])
        #expect(SidebarGrouping.sections(rows, sticky: sticky) == [
            .init(kind: .needsYou, ids: ["late", "mid", "early"]),
            .init(kind: .inactive, ids: ["idle"]),
        ])
        #expect(SidebarGrouping.flatSections(rows).last?.ids == ["mid", "idle"])
        #expect(SidebarGrouping.sections(rows).last?.ids == ["mid", "idle"])
    }

    @Test func statusGroupingStickyWaitingRowKeepsPriorityIfCancelled() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let sticky = SidebarGrouping.sticky(
            forSelectedKey: "s:wait",
            isDraft: false,
            activity: .waiting,
            waitingSince: t2,
            finishedAt: t1
        )
        #expect(sticky == SidebarStickyRow(key: "s:wait", reason: .waiting, arrivedAt: t2))

        // If waiting cancels to idle while still selected, it stays ahead of unread rows until deselected.
        let sections = SidebarGrouping.sections([
            makeGroupCandidate("unread", isUnread: true, finishedAt: t1),
            makeGroupCandidate("wait", activity: .idle, isUnread: false, finishedAt: t1),
        ], sticky: sticky)
        #expect(sections == [
            .init(kind: .needsYou, ids: ["wait", "unread"]),
        ])

        // Draft and idle-read rows don't occupy an active queue.
        #expect(SidebarGrouping.sticky(
            forSelectedKey: "s:d", isDraft: true, activity: .waiting, waitingSince: t1, finishedAt: t1
        ) == nil)
        #expect(SidebarGrouping.sticky(
            forSelectedKey: "s:i", isDraft: false, activity: .idle, waitingSince: nil, finishedAt: t1
        ) == nil)
    }

    @Test func statusGroupingOrdersQuietFolderSections() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let quiet = SidebarGrouping.sections([
            makeGroupCandidate("draft", isDraft: true),
            makeGroupCandidate("star", isStarred: true, recencyDate: t1),
            makeGroupCandidate("recent", recencyDate: t2),
        ])
        #expect(quiet == [
            .init(kind: .drafts, ids: ["draft"]),
            .init(kind: .pinned, ids: ["star"]),
            .init(kind: .inactive, ids: ["recent"]),
        ])
    }

    @Test func pinnedRowsHoldTheirPlaceAsTurnsStartAndFinish() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        func sections(
            pinA: SessionPane.Activity, pinAUnread: Bool, other: SessionPane.Activity
        ) -> [SidebarGrouping.Section<String>] {
            SidebarGrouping.sections([
                makeGroupCandidate("pin-a", isStarred: true, activity: pinA, isUnread: pinAUnread,
                                   finishedAt: t3, runningSince: t3, recencyDate: t3, createdDate: t1),
                makeGroupCandidate("pin-b", isStarred: true, recencyDate: t1, createdDate: t2),
                makeGroupCandidate("other", activity: other, runningSince: t2, recencyDate: t2),
                makeGroupCandidate("idle", recencyDate: t1),
            ])
        }
        // Running, unread, and idle pin-a: Pinned never changes, so nothing jumps over it.
        for (activity, unread) in [(SessionPane.Activity.running, false), (.idle, true), (.idle, false)] {
            #expect(sections(pinA: activity, pinAUnread: unread, other: .running).first
                == .init(kind: .pinned, ids: ["pin-a", "pin-b"]))
        }
        // A finishing unpinned row drops from Running straight to the top of Idle, under Pinned.
        #expect(sections(pinA: .idle, pinAUnread: false, other: .idle) == [
            .init(kind: .pinned, ids: ["pin-a", "pin-b"]),
            .init(kind: .inactive, ids: ["other", "idle"]),
        ])
    }

    @Test func hoverFadeStopsTrackOverlayAndClampNarrowRows() throws {
        // Normal root row: 240pt content, 36pt overlay, 4pt clearance, 24pt fade ramp.
        let normal = try #require(SidebarRowLayout.hoverFadeStops(
            contentWidth: 240, overlayWidth: 36, fadeWidth: 24, clearance: 4))
        #expect(abs(normal.fadeStart - (176.0 / 240.0)) < 0.0001)
        #expect(abs(normal.fadeEnd - (200.0 / 240.0)) < 0.0001)
        #expect(normal.fadeStart < normal.fadeEnd)

        // Narrow row where fade ramp reaches the leading edge: clamps cleanly to 0 without inverting.
        let narrow = try #require(SidebarRowLayout.hoverFadeStops(
            contentWidth: 50, overlayWidth: 36, fadeWidth: 24, clearance: 4))
        #expect(narrow.fadeStart == 0)
        #expect(abs(narrow.fadeEnd - (10.0 / 50.0)) < 0.0001)

        // Ultra-narrow row where overlay + clearance exceeds content width: fully transparent.
        let tiny = try #require(SidebarRowLayout.hoverFadeStops(
            contentWidth: 30, overlayWidth: 36, fadeWidth: 24, clearance: 4))
        #expect(tiny.fadeStart == 0)
        #expect(tiny.fadeEnd == 0)

        // Zero content or zero overlay needs no mask.
        #expect(SidebarRowLayout.hoverFadeStops(contentWidth: 0, overlayWidth: 36, fadeWidth: 24) == nil)
        #expect(SidebarRowLayout.hoverFadeStops(contentWidth: 240, overlayWidth: 0, fadeWidth: 24) == nil)
    }

    @Test func changeStatsCompactCountFormatsThresholdsCleanly() {
        #expect(WorkGlance.compactCount(-5) == "0")
        #expect(WorkGlance.compactCount(0) == "0")
        #expect(WorkGlance.compactCount(42) == "42")
        #expect(WorkGlance.compactCount(999) == "999")
        #expect(WorkGlance.compactCount(1_000) == "1k")
        #expect(WorkGlance.compactCount(1_049) == "1k")
        #expect(WorkGlance.compactCount(1_050) == "1.1k")
        #expect(WorkGlance.compactCount(2_884) == "2.9k")
        #expect(WorkGlance.compactCount(3_200) == "3.2k")
        #expect(WorkGlance.compactCount(9_949) == "9.9k")
        #expect(WorkGlance.compactCount(9_950) == "10k")
        #expect(WorkGlance.compactCount(12_400) == "12k")
        #expect(WorkGlance.compactCount(999_499) == "999k")
        #expect(WorkGlance.compactCount(999_500) == "1m")
        #expect(WorkGlance.compactCount(1_240_000) == "1.2m")
        #expect(WorkGlance.compactCount(9_950_000) == "10m")
    }

    @Test func pinTakesTheStatusSlotUnlessActivityNeedsIt() {
        #expect(SidebarRowLayout.pinLeads(isPinned: true, activity: .idle))
        #expect(SidebarRowLayout.pinLeads(isPinned: true, activity: nil))
        #expect(!SidebarRowLayout.pinLeads(isPinned: false, activity: .idle))
        #expect(!SidebarRowLayout.pinLeads(isPinned: true, activity: .running))
        #expect(!SidebarRowLayout.pinLeads(isPinned: true, activity: .waiting))
        #expect(!SidebarRowLayout.pinLeads(isPinned: true, activity: .failed))
        #expect(!SidebarRowLayout.pinLeads(isPinned: true, activity: .idle, runningCommands: 1))
    }

    @Test func unreadDotYieldsTheStatusSlotToActivity() {
        #expect(SidebarRowLayout.showsUnreadDot(activity: .idle, unread: true))
        #expect(SidebarRowLayout.showsUnreadDot(activity: nil, unread: true))
        #expect(!SidebarRowLayout.showsUnreadDot(activity: .idle, unread: false))
        #expect(!SidebarRowLayout.showsUnreadDot(activity: .running, unread: true))
        #expect(!SidebarRowLayout.showsUnreadDot(activity: .waiting, unread: true))
        #expect(!SidebarRowLayout.showsUnreadDot(activity: .failed, unread: true))
    }

    @Test func markReadHoverButtonShowsOnlyWhenUnreadWithAction() {
        #expect(SidebarRowLayout.markReadSymbol == "envelope.open")
        #expect(SidebarRowLayout.showsMarkReadButton(unread: true, hasAction: true))
        #expect(!SidebarRowLayout.showsMarkReadButton(unread: false, hasAction: true))
        #expect(!SidebarRowLayout.showsMarkReadButton(unread: true, hasAction: false))
        #expect(!SidebarRowLayout.showsMarkReadButton(unread: false, hasAction: false))
    }

    @Test func secondLineLeavesRoomForItsButtons() {
        #expect(SidebarRowLayout.metadataButtonsWidth(showsDone: false, showsReview: false) == 0)
        #expect(SidebarRowLayout.metadataButtonsWidth(showsDone: true, showsReview: false) == 21)
        #expect(SidebarRowLayout.metadataButtonsWidth(showsDone: true, showsReview: true) == 40)
    }

    @Test func estimatedHoverControlsWidthScalesWithVisibleButtons() {
        let menuOnly = SidebarRowLayout.estimatedHoverControlsWidth(
            compact: false, showsMarkRead: false, showsPin: false, showsArchive: false)
        let twoButtons = SidebarRowLayout.estimatedHoverControlsWidth(
            compact: false, showsMarkRead: false, showsPin: true, showsArchive: true)
        let threeButtons = SidebarRowLayout.estimatedHoverControlsWidth(
            compact: false, showsMarkRead: true, showsPin: true, showsArchive: true)
        let compactThree = SidebarRowLayout.estimatedHoverControlsWidth(
            compact: true, showsMarkRead: true, showsPin: true, showsArchive: true)

        #expect(menuOnly == 15)
        #expect(twoButtons == 53)
        #expect(threeButtons == 72)
        #expect(compactThree == 65)
        #expect(compactThree < threeButtons)
    }

    @Test func countUnreadMatchesBuiltGroupsAcrossVisibilityRules() throws {
        let proj = "/tmp/unread-proj"
        let hidden = "/tmp/unread-hidden"
        let hiddenActive = "/tmp/unread-hidden-active"

        let dormantRow = try makeInfo("dormant-unread", workspace: proj, updated: "2026-11-26T05:00:00+00:00")
        let hostedRow = try makeInfo("hosted-unread", workspace: hiddenActive, updated: "2026-11-26T04:00:00+00:00")
        let recentVisible = try makeInfo("recent-visible", workspace: proj, updated: "2026-11-26T03:00:00+00:00")
        let recentHiddenUnstarred = try makeInfo("recent-hidden", workspace: hidden, updated: "2026-11-26T02:00:00+00:00")
        let recentHiddenStarred = try makeInfo("recent-hidden-starred", workspace: hidden, updated: "2026-11-26T01:00:00+00:00")
        let recentInHiddenActive = try makeInfo("recent-hidden-active", workspace: hiddenActive, updated: "2026-11-26T00:30:00+00:00")

        let history = [
            dormantRow, hostedRow, recentVisible,
            recentHiddenUnstarred, recentHiddenStarred, recentInHiddenActive,
        ]
        let hosts: [String: HostStatus] = [
            "hosted-unread": HostStatus(
                hostID: "h1", pid: 1, sessionID: "hosted-unread",
                state: "idle", title: "", outcome: "", turns: 1, unseen: true, updated: 100),
        ]
        let hiddenFolders: Set<String> = [hidden, hiddenActive]
        let starred: Set<String> = ["recent-hidden-starred"]
        let unseen: Set<String> = [
            "dormant-unread", "hosted-unread", "recent-visible",
            "recent-hidden", "recent-hidden-starred", "recent-hidden-active",
        ]

        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: history,
            detachedHostStatuses: hosts,
            pinnedFolders: [],
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starred,
            dormant: [dormantRow])
        let expected = groups.reduce(0) { $0 + $1.unreadCount(unseen) }
        let fast = SidebarRowList.countUnread(
            panes: [],
            projectPathForPane: { $0.projectPath },
            dormant: [dormantRow],
            history: history,
            detachedHostStatuses: hosts,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starred,
            unseenIDs: unseen)

        // Every unseen row except `recent-hidden` (unstarred in an inactive hidden folder) counts.
        #expect(expected == 5)
        #expect(fast == expected)
        #expect(SidebarRowList.countUnread(
            panes: [],
            projectPathForPane: { $0.projectPath },
            dormant: [dormantRow],
            history: history,
            detachedHostStatuses: hosts,
            hiddenFolders: hiddenFolders,
            starredSessionIDs: starred,
            unseenIDs: []) == 0)

        // Resolved dormant project path overrides a stale cached dormant path for hidden-folder activity.
        let staleDormant = try makeInfo("dormant-stale", workspace: "/tmp/old-path", updated: "2026-11-26T05:00:00+00:00")
        let hiddenDormantRecent = try makeInfo("hidden-dormant-recent", workspace: hidden, updated: "2026-11-26T01:00:00+00:00")
        #expect(SidebarRowList.countUnread(
            panes: [],
            projectPathForPane: { $0.projectPath },
            dormant: [staleDormant],
            projectPathForDormant: { _ in hidden },
            history: [hiddenDormantRecent],
            detachedHostStatuses: [:],
            hiddenFolders: [hidden],
            starredSessionIDs: [],
            unseenIDs: ["hidden-dormant-recent"]) == 1)
    }

    @Test func activityTrackerKeepsStartOrderAcrossHeartbeatsWaitingAndRemap() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        var tracker = SidebarActivityTracker()

        // First sighting records start times.
        tracker.sync(activities: [
            (key: "s:a", activity: .running, fallbackDate: t1),
            (key: "p:pane1", activity: .running, fallbackDate: t2),
        ], now: t2)
        #expect(tracker.runningSince["s:a"] == t1)
        #expect(tracker.runningSince["p:pane1"] == t2)

        // Heartbeats with newer fallback dates do not overwrite recorded start times.
        tracker.sync(activities: [
            (key: "s:a", activity: .running, fallbackDate: t3),
            (key: "p:pane1", activity: .waiting, fallbackDate: t3),
        ], now: t3)
        #expect(tracker.runningSince["s:a"] == t1)
        #expect(tracker.runningSince["p:pane1"] == t2, "mid-turn waiting preserves original running start time")
        #expect(tracker.waitingSince["p:pane1"] == t3)

        // Remapping pane key -> session key preserves both timestamps.
        tracker.remap(from: "p:pane1", to: "s:b")
        #expect(tracker.runningSince["p:pane1"] == nil)
        #expect(tracker.runningSince["s:b"] == t2)
        #expect(tracker.waitingSince["s:b"] == t3)

        // Resuming from waiting clears waitingSince while keeping runningSince.
        tracker.record(key: "s:b", activity: .running, at: t3)
        #expect(tracker.waitingSince["s:b"] == nil)
        #expect(tracker.runningSince["s:b"] == t2)

        // Finishing clears tracked start times.
        tracker.record(key: "s:b", activity: .idle, at: t3)
        #expect(tracker.runningSince["s:b"] == nil)

        // Direct .waiting without prior runningSince does not fabricate a runningSince entry,
        // and sync prunes keys that become idle/failed or disappear.
        tracker.sync(activities: [
            (key: "s:a", activity: .idle, fallbackDate: t3),
            (key: "s:w", activity: .waiting, fallbackDate: nil),
        ], now: t3)
        #expect(tracker.runningSince["s:a"] == nil)
        #expect(tracker.runningSince["s:w"] == nil)
        #expect(tracker.waitingSince["s:w"] == t3)

        tracker.sync(activities: [], now: t3)
        #expect(tracker.runningSince.isEmpty)
        #expect(tracker.waitingSince.isEmpty)
    }

    @Test func statusGroupingStickyFailedAndRunningUnreadEdgeCases() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)

        // Selecting a failed row pins it in Inbox; after Clear Error (idle, read) it stays pinned until deselect.
        let failedSticky = SidebarGrouping.sticky(
            forSelectedKey: "s:err",
            isDraft: false,
            activity: .failed,
            waitingSince: nil,
            finishedAt: t1
        )
        #expect(failedSticky == SidebarStickyRow(key: "s:err", reason: .failed, arrivedAt: t1))

        let afterClear = SidebarGrouping.sections([
            makeGroupCandidate("err", activity: .idle, isUnread: false, finishedAt: t1, recencyDate: t1),
            makeGroupCandidate("unread", isUnread: true, finishedAt: t2),
            // A running row that also carries an unread flag stays in Running until its turn completes.
            makeGroupCandidate("run-unread", activity: .running, isUnread: true, runningSince: t2),
        ], sticky: failedSticky)
        #expect(afterClear == [
            .init(kind: .needsYou, ids: ["err", "unread"]),
            .init(kind: .running, ids: ["run-unread"]),
        ])
    }

    @Test func familyStatusGroupingMovesParentAndChildrenTogetherWithAccurateCounts() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        let t4 = Date(timeIntervalSince1970: 400)

        // Family A: idle parent `pA` with a waiting child `cA-wait`, a running child `cA-run`,
        // and an idle child `cA-idle`. Whole family moves to Inbox.
        // Family B: running parent `pB` with an idle child `cB-idle`. Whole family moves to Running.
        // Family C: unstarred idle parent `pC` (old t1) with a starred idle child `cC-star` (t4).
        // Whole family goes to Pinned because a member is starred, leaving `plain` alone in Idle.
        let candidates = [
            makeGroupCandidate("plain", recencyDate: t3),
            makeGroupCandidate("pC", recencyDate: t1),
            makeGroupCandidate("cC-star", forkedFrom: "pC", isStarred: true, recencyDate: t4),
            makeGroupCandidate("pB", activity: .running, runningSince: t2, recencyDate: t2),
            makeGroupCandidate("cB-idle", forkedFrom: "pB", recencyDate: t1),
            makeGroupCandidate("pA", recencyDate: t1),
            makeGroupCandidate("cA-idle", forkedFrom: "pA", recencyDate: t1),
            makeGroupCandidate("cA-run", forkedFrom: "pA", activity: .running, runningSince: t3),
            makeGroupCandidate("cA-wait", forkedFrom: "pA", activity: .waiting, waitingSince: t1),
            makeGroupCandidate("solo-wait", activity: .waiting, waitingSince: t2),
        ]

        let sections = SidebarGrouping.familySections(candidates)
        #expect(sections.map(\.kind) == [.pinned, .needsYou, .running, .inactive])
        #expect(sections[3].ids == ["plain"])

        // Inbox: Family A (waiting at t1) comes before solo-wait (waiting at t2).
        let needs = sections[1]
        #expect(needs.activeIDs == ["cA-wait", "cA-run", "solo-wait"])

        // Laying out Inbox with quiet folding keeps pA -> cA-wait, cA-run visible and tucks cA-idle!
        let needsNodes = SidebarForkTree.layoutNodes(
            items: needs.ids.map { id in
                let cand = candidates.first { $0.id == id }!
                return SidebarForkTree.Item(
                    id: id,
                    sessionID: cand.sessionID,
                    forkedFrom: cand.forkedFrom,
                    tier: needs.memberTiers[id] ?? 4,
                    title: id,
                    isActive: needs.activeIDs.contains(id)
                )
            },
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(needsNodes.count == 5)
        if case .item(let r0) = needsNodes[0],
           case .item(let r1) = needsNodes[1],
           case .item(let r2) = needsNodes[2],
           case .quietToggle(let toggle) = needsNodes[3],
           case .item(let r4) = needsNodes[4] {
            #expect([r0.id, r1.id, r2.id, r4.id] == ["pA", "cA-wait", "cA-run", "solo-wait"])
            #expect(r0.depth == 0)
            #expect(r1.depth == 1 && r1.isFirstSibling && !r1.isLastSibling)
            #expect(r2.depth == 1 && !r2.isFirstSibling && !r2.isLastSibling)
            #expect(toggle.parentSessionID == "pA" && toggle.hiddenTotalCount == 1 && toggle.isLastSibling)
            #expect(r4.depth == 0)
        } else {
            Issue.record("Unexpected layout nodes in Inbox: \(needsNodes)")
        }

        // Running: Family B (pB + cB-idle); folding tucks cB-idle behind pB's pill.
        let running = sections[2]
        #expect(running.activeIDs == ["pB"])
        let runningNodes = SidebarForkTree.layoutNodes(
            items: running.ids.map { id in
                let cand = candidates.first { $0.id == id }!
                return SidebarForkTree.Item(
                    id: id, sessionID: cand.sessionID, forkedFrom: cand.forkedFrom,
                    tier: running.memberTiers[id] ?? 4, title: id,
                    isActive: running.activeIDs.contains(id)
                )
            },
            foldQuietBranches: true,
            preserveRootOrder: true
        )
        #expect(runningNodes.count == 1)
        if case .item(let pB) = runningNodes[0] {
            #expect(pB.id == "pB")
            #expect(pB.collapseControl == .activeQuiet(count: 1, isExpanded: false))
        }

        // Pinned: Family C stays together with `cC-star` nested under its parent.
        let idle = sections[0]
        let idleRows = SidebarForkTree.layoutNodes(
            items: idle.ids.map { id in
                let cand = candidates.first { $0.id == id }!
                return SidebarForkTree.Item(
                    id: id, sessionID: cand.sessionID, forkedFrom: cand.forkedFrom,
                    tier: idle.memberTiers[id] ?? 4, title: id
                )
            },
            preserveRootOrder: true
        ).compactMap { node -> SidebarForkTree.LaidOut<String>? in
            if case .item(let laid) = node { return laid }
            return nil
        }
        #expect(idleRows.map(\.id) == ["pC", "cC-star"])
        #expect(idleRows[0].depth == 0)
        #expect(idleRows[1].depth == 1)
    }

    @Test func familyMovesTogetherWhenReadChildIsDeselected() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let sticky = SidebarGrouping.sticky(
            forSelectedKey: "s:child",
            isDraft: false,
            activity: .idle,
            waitingSince: nil,
            finishedAt: t2, isUnread: true, inProject: true
        )
        let candidates = [
            makeGroupCandidate("parent", recencyDate: t1),
            makeGroupCandidate("child", forkedFrom: "parent", isUnread: false, finishedAt: t2, recencyDate: t2),
            makeGroupCandidate("other-unread", isUnread: true, finishedAt: t1),
        ]

        let held = SidebarGrouping.familySections(candidates, sticky: sticky)
        #expect(held.map(\.kind) == [.needsYou])
        #expect(held.first?.ids == ["child", "parent", "other-unread"])
        #expect(held.first?.activeIDs == ["other-unread"])
        let released = SidebarGrouping.familySections(candidates)
        #expect(released.map(\.kind) == [.needsYou, .inactive])
        #expect(released[0].ids == ["other-unread"])
        #expect(Set(released[1].ids) == ["parent", "child"])
    }

    @Test func transitionPlannerKeepsIdentityForInPlaceSectionChangeAndRelocatesAcrossRows() {
        var planner = SidebarTransitionPlanner()
        let snap: (String, SidebarSectionKind?) -> SidebarRowIdentitySnapshot = {
            SidebarRowIdentitySnapshot(rowID: $0, section: $1)
        }

        // Initial render starts every row at generation 0 with neutral arrival.
        let initial = planner.resolve([
            snap("a", .needsYou),
            snap("r", .running),
            snap("b", .inactive),
            snap("c", .inactive),
        ])
        #expect(initial["a"] == .init(renderID: "a#0", arrivalDirection: .neutral))
        #expect(initial["r"] == .init(renderID: "r#0", arrivalDirection: .neutral))
        #expect(initial["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))

        // Repeated identical resolves (e.g. unrelated SwiftUI body passes) are idempotent.
        let repeated = planner.resolve([
            snap("a", .needsYou),
            snap("r", .running),
            snap("b", .inactive),
            snap("c", .inactive),
        ])
        #expect(repeated == initial)

        // Row "a" moves from Inbox down into Idle past "r" and "b":
        // only "a" bumps generation (fromAbove); "r", "b", "c" keep their IDs to glide cleanly.
        let movedDown = planner.resolve([
            snap("r", .running),
            snap("b", .inactive),
            snap("a", .inactive),
            snap("c", .inactive),
        ])
        #expect(movedDown["a"] == .init(renderID: "a#1", arrivalDirection: .fromAbove))
        #expect(movedDown["r"] == .init(renderID: "r#0", arrivalDirection: .neutral))
        #expect(movedDown["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))
        #expect(movedDown["c"] == .init(renderID: "c#0", arrivalDirection: .neutral))

        // Row "a" moves back up from Idle to Inbox (e.g. Mark as Unread):
        // only "a" bumps generation (fromBelow).
        let movedUp = planner.resolve([
            snap("a", .needsYou),
            snap("r", .running),
            snap("b", .inactive),
            snap("c", .inactive),
        ])
        #expect(movedUp["a"] == .init(renderID: "a#2", arrivalDirection: .fromBelow))
        #expect(movedUp["r"] == .init(renderID: "r#0", arrivalDirection: .neutral))
        #expect(movedUp["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))

        // Quiet transition where "r" finishes and "a" stays at index 0 moving Inbox -> Idle
        // without crossing any row: "a" keeps its identity (no flicker/blink).
        _ = planner.resolve([
            snap("a", .needsYou),
            snap("b", .inactive),
            snap("c", .inactive),
        ])
        let inPlaceToIdle = planner.resolve([
            snap("a", .inactive),
            snap("b", .inactive),
            snap("c", .inactive),
        ])
        #expect(inPlaceToIdle["a"] == .init(renderID: "a#2", arrivalDirection: .neutral))
        #expect(inPlaceToIdle["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))
        #expect(inPlaceToIdle["c"] == .init(renderID: "c#0", arrivalDirection: .neutral))
        // Removed row "r" was pruned.
        #expect(planner.generations["r"] == nil)
    }

    @Test func transitionPlannerHandlesBatchSectionMovesAndSameSectionJumps() {
        var planner = SidebarTransitionPlanner()
        let snap: (String, SidebarSectionKind?) -> SidebarRowIdentitySnapshot = {
            SidebarRowIdentitySnapshot(rowID: $0, section: $1)
        }

        // Two rows leave Inbox at once past two Running rows: Running rows stay intact.
        _ = planner.resolve([
            snap("n1", .needsYou),
            snap("n2", .needsYou),
            snap("r1", .running),
            snap("r2", .running),
            snap("i1", .inactive),
        ])
        let batchDown = planner.resolve([
            snap("r1", .running),
            snap("r2", .running),
            snap("n1", .inactive),
            snap("n2", .inactive),
            snap("i1", .inactive),
        ])
        #expect(batchDown["n1"] == .init(renderID: "n1#1", arrivalDirection: .fromAbove))
        #expect(batchDown["n2"] == .init(renderID: "n2#1", arrivalDirection: .fromAbove))
        #expect(batchDown["r1"] == .init(renderID: "r1#0", arrivalDirection: .neutral))
        #expect(batchDown["r2"] == .init(renderID: "r2#0", arrivalDirection: .neutral))
        #expect(batchDown["i1"] == .init(renderID: "i1#0", arrivalDirection: .neutral))

        // Same-section star jump (bottom row moves up >= 2 slots within Idle):
        // only the jumped row relocates; intermediate rows glide down together.
        _ = planner.resolve([
            snap("i0", .inactive),
            snap("i1", .inactive),
            snap("i2", .inactive),
            snap("i3", .inactive),
        ])
        let starredJump = planner.resolve([
            snap("i3", .inactive),
            snap("i0", .inactive),
            snap("i1", .inactive),
            snap("i2", .inactive),
        ])
        #expect(starredJump["i3"] == .init(renderID: "i3#1", arrivalDirection: .fromBelow))
        #expect(starredJump["i0"] == .init(renderID: "i0#0", arrivalDirection: .neutral))
        #expect(starredJump["i1"] == .init(renderID: "i1#0", arrivalDirection: .neutral))
        #expect(starredJump["i2"] == .init(renderID: "i2#0", arrivalDirection: .neutral))

        // Inserting a brand-new draft at the top never relocates existing rows.
        let withNewDraft = planner.resolve([
            snap("draft", .drafts),
            snap("i3", .inactive),
            snap("i0", .inactive),
            snap("i1", .inactive),
            snap("i2", .inactive),
        ])
        #expect(withNewDraft["draft"] == .init(renderID: "draft#0", arrivalDirection: .neutral))
        #expect(withNewDraft["i3"] == .init(renderID: "i3#1", arrivalDirection: .neutral))
        #expect(withNewDraft["i0"] == .init(renderID: "i0#0", arrivalDirection: .neutral))
    }

    @Test func folderItemOrderKeyIsStableAcrossRecentDormantAndHostedRowKinds() throws {
        let info = try makeInfo("sess-42", workspace: "/tmp/demo", updated: "2026-12-01T10:05:00Z")
        let host = HostStatus(
            hostID: "h-42", pid: 4242, sessionID: info.id, state: "idle",
            title: "Demo", outcome: "done", turns: 1, unseen: false, updated: 100
        )
        let recentEntry = SidebarForkTree.Entry(
            row: .recent(info), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let dormantEntry = SidebarForkTree.Entry(
            row: .dormant(info), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let hostedEntry = SidebarForkTree.Entry(
            row: .hosted(HostedSession(info: info, host: host)), depth: 0, isFork: false,
            directChildCount: 0, totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let recentItem = SidebarFolderItem.row(recentEntry, section: .inactive)
        let dormantItem = SidebarFolderItem.row(dormantEntry, section: .inactive)
        let hostedItem = SidebarFolderItem.row(hostedEntry, section: .inactive)
        #expect(Set([recentItem.id, dormantItem.id, hostedItem.id]).count == 3)
        #expect(recentItem.orderKey == dormantItem.orderKey)
        #expect(dormantItem.orderKey == hostedItem.orderKey)

        // Transition state also keeps the same ForEach render ID when waking in place so
        // clicking a recent/dormant/hosted row snaps selection immediately without playing a transition.
        let state = SidebarFolderTransitionState()
        let before = state.resolve([recentItem])
        let middle = state.resolve([dormantItem])
        let after = state.resolve([hostedItem])
        #expect(before.map(\.id) == middle.map(\.id))
        #expect(middle.map(\.id) == after.map(\.id))
        #expect(after.first?.arrivalDirection == .neutral)
    }

    @Test func transitionPlannerHandlesSimultaneousMovesLocalSwapsAndModeSwitches() {
        var planner = SidebarTransitionPlanner()
        let snap: (String, SidebarSectionKind?) -> SidebarRowIdentitySnapshot = {
            SidebarRowIdentitySnapshot(rowID: $0, section: $1)
        }

        // Case A: "a" jumps Inbox -> Idle below "c" at the same time "b" transitions
        // Running -> Idle above "c". "b" did not cross any row (stays in backbone), only "a" relocates.
        _ = planner.resolve([
            snap("a", .needsYou),
            snap("b", .running),
            snap("c", .inactive),
        ])
        let simultaneous = planner.resolve([
            snap("b", .inactive),
            snap("c", .inactive),
            snap("a", .inactive),
        ])
        #expect(simultaneous["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))
        #expect(simultaneous["c"] == .init(renderID: "c#0", arrivalDirection: .neutral))
        #expect(simultaneous["a"] == .init(renderID: "a#1", arrivalDirection: .fromAbove))

        // Case B: Adjacent 1-slot swap within Idle while two other rows leave for Inbox.
        // Section-local delta for "a"/"b" is 1 (< 2), so neither falsely relocates.
        var localPlanner = SidebarTransitionPlanner()
        _ = localPlanner.resolve([
            snap("a", .inactive),
            snap("b", .inactive),
            snap("x", .inactive),
            snap("y", .inactive),
        ])
        let localSwapWithCrossMove = localPlanner.resolve([
            snap("x", .needsYou),
            snap("y", .needsYou),
            snap("b", .inactive),
            snap("a", .inactive),
        ])
        #expect(localSwapWithCrossMove["x"] == .init(renderID: "x#1", arrivalDirection: .fromBelow))
        #expect(localSwapWithCrossMove["y"] == .init(renderID: "y#1", arrivalDirection: .fromBelow))
        #expect(localSwapWithCrossMove["a"] == .init(renderID: "a#0", arrivalDirection: .neutral))
        #expect(localSwapWithCrossMove["b"] == .init(renderID: "b#0", arrivalDirection: .neutral))

        // Same-section downward jump >= 2 (unstarring top Idle row to bottom): relocates fromAbove.
        var unstarPlanner = SidebarTransitionPlanner()
        _ = unstarPlanner.resolve([
            snap("s", .inactive),
            snap("i1", .inactive),
            snap("i2", .inactive),
            snap("i3", .inactive),
        ])
        let unstarred = unstarPlanner.resolve([
            snap("i1", .inactive),
            snap("i2", .inactive),
            snap("i3", .inactive),
            snap("s", .inactive),
        ])
        #expect(unstarred["s"] == .init(renderID: "s#1", arrivalDirection: .fromAbove))
        #expect(unstarred["i1"] == .init(renderID: "i1#0", arrivalDirection: .neutral))
        #expect(unstarred["i2"] == .init(renderID: "i2#0", arrivalDirection: .neutral))
        #expect(unstarred["i3"] == .init(renderID: "i3#0", arrivalDirection: .neutral))

        // Switching classic (section: nil) <-> byStatus keeps in-order rows anchored.
        var modePlanner = SidebarTransitionPlanner()
        _ = modePlanner.resolve([
            snap("r1", nil),
            snap("r2", nil),
            snap("r3", nil),
        ])
        let toStatus = modePlanner.resolve([
            snap("r3", .needsYou),
            snap("r1", .inactive),
            snap("r2", .inactive),
        ])
        #expect(toStatus["r3"] == .init(renderID: "r3#1", arrivalDirection: .fromBelow))
        #expect(toStatus["r1"] == .init(renderID: "r1#0", arrivalDirection: .neutral))
        #expect(toStatus["r2"] == .init(renderID: "r2#0", arrivalDirection: .neutral))
    }

    @Test func transitionPlannerPreservesDraftPaneIdentityReduceMotionAndDuplicates() throws {
        // Blank draft pane binding its first sessionID (`p:<uuid>` -> `s:<id>`) at index 0
        // keeps its render ID instead of flashing out and back in.
        var draftPlanner = SidebarTransitionPlanner()
        let paneID = UUID()
        let beforeBind = draftPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "p:\(paneID.uuidString)", section: .drafts, paneID: paneID),
            SidebarRowIdentitySnapshot(rowID: "s:existing", section: .inactive),
        ])
        let afterBind = draftPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "s:new-sess", section: .running, paneID: paneID),
            SidebarRowIdentitySnapshot(rowID: "s:existing", section: .inactive),
        ])
        #expect(afterBind["s:new-sess"]?.renderID == beforeBind["p:\(paneID.uuidString)"]?.renderID)
        #expect(afterBind["s:new-sess"]?.arrivalDirection == .neutral)

        // Under Reduce Motion, moving rows across sections never bump render IDs.
        var rmPlanner = SidebarTransitionPlanner()
        let rmInitial = rmPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "a", section: .needsYou),
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
            SidebarRowIdentitySnapshot(rowID: "c", section: .inactive),
        ], reduceMotion: true)
        let rmMoved = rmPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
            SidebarRowIdentitySnapshot(rowID: "c", section: .inactive),
            SidebarRowIdentitySnapshot(rowID: "a", section: .inactive),
        ], reduceMotion: true)
        #expect(rmMoved["a"] == rmInitial["a"])
        #expect(rmMoved["a"]?.arrivalDirection == .neutral)

        // Removed-then-reinserted row resets cleanly to generation 0, and rapid consecutive moves
        // increment monotonically.
        var rapidPlanner = SidebarTransitionPlanner()
        _ = rapidPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "a", section: .needsYou),
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
        ])
        let m1 = rapidPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
            SidebarRowIdentitySnapshot(rowID: "a", section: .inactive),
        ])
        let m2 = rapidPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "a", section: .needsYou),
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
        ])
        #expect(m1["a"] == .init(renderID: "a#1", arrivalDirection: .fromAbove))
        #expect(m2["a"] == .init(renderID: "a#2", arrivalDirection: .fromBelow))
        _ = rapidPlanner.resolve([SidebarRowIdentitySnapshot(rowID: "b", section: .inactive)])
        let reinserted = rapidPlanner.resolve([
            SidebarRowIdentitySnapshot(rowID: "a", section: .needsYou),
            SidebarRowIdentitySnapshot(rowID: "b", section: .inactive),
        ])
        #expect(reinserted["a"] == .init(renderID: "a#0", arrivalDirection: .neutral))

        // Duplicate row keys mixed with quiet-fork toggles emit unique ForEach IDs.
        let info1 = try makeInfo("dup-1", workspace: "/tmp/demo", updated: "2026-12-01T10:05:00Z")
        let info2 = try makeInfo("other-2", workspace: "/tmp/demo", updated: "2026-12-01T10:04:00Z")
        let e1a = SidebarForkTree.Entry(
            row: .recent(info1), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let e1b = SidebarForkTree.Entry(
            row: .dormant(info1), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let e2 = SidebarForkTree.Entry(
            row: .recent(info2), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let folderState = SidebarFolderTransitionState()
        let toggle = SidebarForkTree.QuietToggle(
            parentSessionID: "dup-1",
            hiddenDirectCount: 2,
            hiddenTotalCount: 2,
            depth: 1,
            isFirstSibling: false,
            isLastSibling: true,
            ancestorHasMoreSiblings: []
        )
        let mixed = folderState.resolve([
            .row(e1a, section: .needsYou),
            .quietForksToggle(toggle, section: .needsYou),
            .row(e1b, section: .inactive),
            .row(e2, section: .inactive),
        ])
        #expect(Set(mixed.map(\.id)).count == mixed.count)
        #expect(mixed[1].id == "quiet-forks-dup-1#0")

        // When a family with an inline quiet toggle moves across a stationary row (Running -> Inbox),
        // the toggle relocates cohesively (bumped generation + fromBelow) alongside its parent row.
        let familyTransition = SidebarFolderTransitionState()
        let stationary = SidebarForkTree.Entry(
            row: .recent(info2), depth: 0, isFork: false, directChildCount: 0,
            totalDescendantCount: 0, isCollapsed: false, parentTitle: nil
        )
        let beforeMove = familyTransition.resolve([
            .row(stationary, section: .needsYou),
            .row(e1a, section: .running),
            .quietForksToggle(toggle, section: .running),
        ])
        let afterMove = familyTransition.resolve([
            .row(e1a, section: .needsYou),
            .quietForksToggle(toggle, section: .needsYou),
            .row(stationary, section: .needsYou),
        ])
        #expect(beforeMove[2].id == "quiet-forks-dup-1#0")
        #expect(afterMove[0].id == "s:dup-1#1")
        #expect(afterMove[0].arrivalDirection == .fromBelow)
        #expect(afterMove[1].id == "quiet-forks-dup-1#1")
        #expect(afterMove[1].arrivalDirection == .fromBelow)
        #expect(afterMove[2].id == "s:other-2#0")
    }
}

extension SidebarTests {
    // MARK: - Flat sidebar mode

    @Test func flatSectionsPrioritizeAttentionAndSortEachQueue() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        let candidates = [
            makeGroupCandidate("idle-old", recencyDate: t1),
            makeGroupCandidate("running-later", activity: .running, isUnread: true, runningSince: t2),
            makeGroupCandidate("unread-older", isUnread: true, finishedAt: t1),
            makeGroupCandidate("waiting-later", activity: .waiting, waitingSince: t3),
            makeGroupCandidate("running-earlier", isStarred: true, activity: .running, runningSince: t1),
            makeGroupCandidate("failed-later", activity: .failed, isUnread: true, finishedAt: t2),
            makeGroupCandidate("idle-pinned", isStarred: true, recencyDate: t1),
            makeGroupCandidate("pinned-unread", isStarred: true, isUnread: true, finishedAt: t1),
            makeGroupCandidate("pinned-new", isStarred: true, recencyDate: t3),
            makeGroupCandidate("unread-newer", isUnread: true, finishedAt: t3),
            makeGroupCandidate("waiting-earlier", isStarred: true, activity: .waiting, waitingSince: t2),
            makeGroupCandidate("failed-earlier", activity: .failed, finishedAt: t1),
            makeGroupCandidate("idle-new", recencyDate: t3),
            makeGroupCandidate("draft", isDraft: true),
        ]
        #expect(SidebarGrouping.flatSections(candidates) == [
            // Pins stay together whatever their status, and are sorted by it.
            .init(kind: .pinned, ids: ["waiting-earlier", "pinned-unread", "running-earlier", "pinned-new", "idle-pinned"]),
            .init(kind: .needsYou, ids: ["waiting-later", "failed-earlier", "failed-later"]),
            .init(kind: .drafts, ids: ["draft"]),
            .init(kind: .unread, ids: ["unread-newer", "unread-older"]),
            .init(kind: .running, ids: ["running-later"]),
            .init(kind: .read, ids: ["idle-new", "idle-old"]),
        ])
    }

    @Test func resolvedAttentionKeepsItsPositionUntilDeselected() {
        let date = Date(timeIntervalSince1970: 100)
        for activity in [SessionPane.Activity.waiting, .failed, .idle] {
            let sticky = SidebarGrouping.sticky(
                forSelectedKey: "s:selected", isDraft: false, activity: activity,
                waitingSince: date, finishedAt: date, workStatus: activity == .idle ? .review : nil
            )
            for resolved in [SessionPane.Activity.idle, .running] {
                let rows = [makeGroupCandidate("selected", activity: resolved)]
                let flat = SidebarGrouping.flatSections(rows, sticky: sticky)
                #expect(flat.first?.kind == .needsYou)
                #expect(flat.first?.liveCount == 0)
                #expect(SidebarGrouping.sections(rows, sticky: sticky).first?.kind == .needsYou)
                #expect(SidebarGrouping.flatSections(rows).first?.kind == (resolved == .idle ? .read : .running))
                #expect(SidebarGrouping.sections(rows).first?.kind == (resolved == .idle ? .inactive : .running))
            }
        }
    }

    @Test func pendingVerificationKeepsUnreadWithoutPromotingProjectAttention() {
        for status in [WorkSnapshot.Status.waiting, .unverified, .done] {
            let row = makeGroupCandidate("reply", workStatus: status, isUnread: true)
            #expect(SidebarGrouping.sections([row]).first?.kind == .inactive)
            #expect(SidebarGrouping.flatSections([row]).first?.kind == .unread)
        }
    }

    @Test func selectedRunningRowStillSurfacesNewRequestsFailuresAndBlockers() throws {
        let sticky = try #require(SidebarGrouping.sticky(
            forSelectedKey: "s:mid", isDraft: false, activity: .running, waitingSince: nil, finishedAt: nil
        ))
        for row in [
            makeGroupCandidate("mid", activity: .waiting),
            makeGroupCandidate("mid", activity: .failed),
            makeGroupCandidate("mid", workStatus: .blocked),
            makeGroupCandidate("mid", workStatus: .review),
        ] {
            let flat = SidebarGrouping.flatSections([row], sticky: sticky)
            #expect(flat.first?.kind == .needsYou)
            #expect(flat.first?.liveCount == 1)
            #expect(SidebarGrouping.sections([row], sticky: sticky).first?.kind == .needsYou)
            let live = SidebarGrouping.sticky(
                forSelectedKey: row.key, isDraft: false, activity: row.activity,
                waitingSince: nil, finishedAt: nil, workStatus: row.workStatus
            )
            let promoted = sticky.promoting(to: live)
            #expect(promoted == live)
            #expect(promoted.promoting(to: sticky) == promoted)
        }
    }

    @Test func selectedRunningRowKeepsItsProjectPlaceButLeavesStatusRunningAfterFinishing() {
        let start = Date(timeIntervalSince1970: 100)
        let sticky = SidebarGrouping.sticky(
            forSelectedKey: "s:mid", isDraft: false, activity: .running,
            waitingSince: nil, finishedAt: nil, runningSince: start
        )
        for unread in [true, false] {
            let rows = [
                makeGroupCandidate("late", activity: .running, runningSince: start.addingTimeInterval(10)),
                makeGroupCandidate("mid", isUnread: unread, finishedAt: start.addingTimeInterval(20)),
                makeGroupCandidate("early", activity: .running, runningSince: start.addingTimeInterval(-10)),
            ]
            let flat = SidebarGrouping.flatSections(rows, sticky: sticky)
            // Status moves it out of the Running tray, to wait with the unread replies or, seen
            // as it came in, straight to Read.
            let mid = SidebarGrouping.FlatSection(kind: unread ? .unread : .read, ids: ["mid"])
            let running = SidebarGrouping.FlatSection(kind: .running, ids: ["early", "late"])
            #expect(flat == (unread ? [mid, running] : [running, mid]))
            #expect(SidebarGrouping.sections(rows, sticky: sticky) == [
                .init(kind: .running, ids: ["early", "mid", "late"]),
            ])
            #expect(SidebarGrouping.flatSections(rows).first { $0.ids.contains("mid") }?.kind == (unread ? .unread : .read))
            #expect(SidebarGrouping.sections(rows).first { $0.ids.contains("mid") }?.kind == (unread ? .needsYou : .inactive))
        }
    }

    @Test func pinningCanMoveSelectedUnreadImmediately() {
        let sticky = SidebarGrouping.sticky(
            forSelectedKey: "s:reply", isDraft: false, activity: .idle, waitingSince: nil, finishedAt: nil, isUnread: true
        )
        func section(pinned: Bool, unread: Bool) -> SidebarFlatSectionKind? {
            let row = makeGroupCandidate("reply", isStarred: pinned, isUnread: unread)
            return SidebarGrouping.flatSections([row], sticky: sticky).first?.kind
        }
        #expect(section(pinned: false, unread: true) == .unread)
        #expect(section(pinned: true, unread: true) == .pinned)
        #expect(section(pinned: true, unread: false) == .pinned)
        // Read while open: it goes where it will be found later.
        #expect(section(pinned: false, unread: false) == .read)
    }

    @Test func readingOldReplyReturnsItToItsConversationDate() {
        let old = Date(timeIntervalSince1970: 100)
        let recent = old.addingTimeInterval(100)
        let rows = [
            makeGroupCandidate("recent", recencyDate: recent),
            makeGroupCandidate("read", recencyDate: old),
            makeGroupCandidate("pin", isStarred: true, recencyDate: recent),
            makeGroupCandidate("read-pin", isStarred: true, recencyDate: old),
        ]
        #expect(SidebarGrouping.flatSections(rows) == [
            .init(kind: .pinned, ids: ["pin", "read-pin"]),
            .init(kind: .read, ids: ["recent", "read"]),
        ])
    }

    @Test func flatSectionsOmitEmptyBuckets() {
        let candidates: [SidebarGrouping.Candidate<String>] = [
            .init(
                id: "only-idle", key: "s:only-idle", isDraft: false, isStarred: false,
                activity: .idle, isUnread: false,
                waitingSince: nil, finishedAt: nil, runningSince: nil,
                recencyDate: Date(timeIntervalSince1970: 1_700_000_000)
            ),
        ]
        #expect(SidebarGrouping.flatSections(candidates) == [
            .init(kind: .read, ids: ["only-idle"]),
        ])
        #expect(SidebarGrouping.flatSections([SidebarGrouping.Candidate<String>]()).isEmpty)
    }

    @Test func groupModeKeepsLegacyRawValues() {
        // Saved by the old Flat List / Project Folders setting; must still load.
        #expect(SidebarGroupMode(rawValue: "flat") == .status)
        #expect(SidebarGroupMode(rawValue: "folders") == .project)
        #expect(SidebarGroupMode(rawValue: "none") == SidebarGroupMode.none)
        #expect(SidebarGroupMode.allCases.map(\.title) == ["Status", "To Do", "Projects", "Recent"])
        #expect(SidebarSortMode.allCases.map(\.title) == ["Stable", "Status", "Recent"])
        #expect(SidebarSortMode.preference(nil) == .stable)
        #expect(SidebarSortMode.preference("status") == .byStatus)
        #expect(SidebarSortMode.preference("classic") == .classic)
        #expect(SidebarFlatSectionKind.allCases.map(\.title) == ["Pinned", "Needs You", "Drafts", "Unread", "Running", "Read", "To Do", "Done"])
    }

    @Test func optionsHelpNamesSortOnlyForProjects() {
        #expect(SidebarOptionsControl.help(groupMode: .project, sortMode: .classic)
            == "Sidebar View: Projects, Sort Within Projects: Recent")
        #expect(SidebarOptionsControl.help(groupMode: .status, sortMode: .classic) == "Sidebar View: Status")
    }

    @Test func filterBadgeIsTheProjectsInitialsOrACount() {
        #expect(SidebarFilterControl.initials("platform-engineering") == "PE")
        #expect(SidebarFilterControl.initials("pcode") == "PC")
        #expect(SidebarFilterControl.initials(".dotfiles") == "DO")
        #expect(SidebarFilterControl.initials("x") == "X")
        #expect(SidebarFilterControl.initials("~") == "~")
    }

    @Test func filterSummaryKeepsUnreadSeparateFromProjects() {
        #expect(SidebarFilterControl.summary(projects: [], filter: [], unreadOnly: false) == "All Projects")
        #expect(SidebarFilterControl.summary(projects: [], filter: [], unreadOnly: true) == "unread only")
    }

    @Test func buildProjectGroupsResolvesConductorProfileDisplayNamesInsteadOfRawUUIDs() throws {
        let profileID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let deletedProfileID = try #require(UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
        let workConductorPath = Paths.normalize(
            "/tmp/pcode-state/pcode/conductor/profiles/\(profileID.uuidString.lowercased())")
        let deletedConductorPath = Paths.normalize(
            "/tmp/pcode-state/pcode/conductor/profiles/\(deletedProfileID.uuidString.lowercased())")
        let defaultConductorPath = Paths.normalize("/tmp/pcode-state/pcode/conductor")
        let repoPath = Paths.normalize("/tmp/work/pcode")

        func makeInfo(_ id: String, workspace: String) throws -> SessionInfo {
            let json = """
            {"id":"\(id)","workspace":"\(workspace)","updated":"2026-12-01T00:00:00+00:00","title":"\(id)","turns":1}
            """
            return try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }

        let groups = ProjectGroupBuilder.groups(
            panes: [],
            projectPathForPane: { $0.projectPath },
            history: [
                try makeInfo("s-work", workspace: workConductorPath),
                try makeInfo("s-deleted", workspace: deletedConductorPath),
                try makeInfo("s-default", workspace: defaultConductorPath),
                try makeInfo("s-repo", workspace: repoPath),
            ],
            detachedHostStatuses: [:],
            pinnedFolders: [],
            hiddenFolders: [],
            profileName: { $0 == profileID ? "Work" : nil }
        )

        let namesByPath = Dictionary(uniqueKeysWithValues: groups.map { ($0.path, $0.name) })
        #expect(namesByPath[workConductorPath] == "Conductor (Work)")
        #expect(namesByPath[deletedConductorPath] == "Conductor")
        #expect(namesByPath[defaultConductorPath] == "Conductor")
        #expect(namesByPath[repoPath] == "pcode")

        // Even a directly constructed group without `displayName` never leaks a raw UUID.
        let fallbackGroup = ProjectGroup(path: deletedConductorPath, openPanes: [], recentSessions: [])
        #expect(fallbackGroup.name == "Conductor")
        #expect(ProjectGroup.displayName(forPath: NSHomeDirectory()) == "~")
    }

    @Test func folderDropRejectsNonDirectoryFilesAndAcceptsDirectories() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("sidebar-drop-test-\(UUID().uuidString)")
        let dirA = tempRoot.appendingPathComponent("project-a", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("project-b", isDirectory: true)
        let fileURL = tempRoot.appendingPathComponent("notes.txt", isDirectory: false)
        let missingURL = tempRoot.appendingPathComponent("does-not-exist", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: fileURL)
        defer { try? fm.removeItem(at: tempRoot) }

        // Pure URL filtering keeps unique existing directories and skips regular/missing files.
        #expect(SidebarFolderDrop.directoryPaths(from: [fileURL, missingURL]).isEmpty)
        #expect(SidebarFolderDrop.directoryPaths(from: [fileURL, dirA, dirA, dirB])
            == [dirA.standardizedFileURL.path, dirB.standardizedFileURL.path])

        // Drag pasteboard validation rejects non-directory files before highlighting the drop target.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL])
        #expect(!SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: false))
        #expect(!SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: true))

        pasteboard.clearContents()
        pasteboard.writeObjects([dirA as NSURL])
        #expect(SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: false))

        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL, dirB as NSURL])
        #expect(SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: false))
        #expect(SidebarFolderDrop.directoryPaths(on: pasteboard) == [dirB.standardizedFileURL.path])

        // Empty pasteboard falls back to explicit folder UTType conformance.
        pasteboard.clearContents()
        #expect(!SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: false))
        #expect(SidebarFolderDrop.canAccept(pasteboard: pasteboard, hasFolderProvider: true))
    }

    @Test func activeFilterPillsShowReadableLabelsAndRespectViewMode() {
        let api = ProjectGroup(path: "/work/acme-api", openPanes: [], recentSessions: [])
        let web = ProjectGroup(path: "/work/acme-web", openPanes: [], recentSessions: [])
        let dupApi = ProjectGroup(path: "/other/acme-api", openPanes: [], recentSessions: [])

        // Unfiltered produces no bar pills.
        #expect(SidebarActiveFilterPill.pills(
            projects: [api, web], filter: [], unreadOnly: false, hideInactive: false, groupMode: .status
        ).isEmpty)

        // Project filter + Unread Only shows full project name (not initials) and Unread Only.
        let pills = SidebarActiveFilterPill.pills(
            projects: [api, web], filter: [api.path], unreadOnly: true, hideInactive: false, groupMode: .status
        )
        #expect(pills.map(\.kind) == [.project(api.path), .unreadOnly])
        #expect(pills.map(\.label) == ["acme-api", "Unread Only"])

        // Duplicate project names are disambiguated cleanly.
        let dupPills = SidebarActiveFilterPill.pills(
            projects: [api, dupApi], filter: [dupApi.path], unreadOnly: false
        )
        #expect(dupPills.count == 1)
        #expect(dupPills[0].label.contains("acme-api"))
        #expect(dupPills[0].label.contains("/other/acme-api"))

        // Hide Inactive Projects appears only in Projects view when Unread Only is off.
        let projectPills = SidebarActiveFilterPill.pills(
            projects: [api, web], filter: [], unreadOnly: false, hideInactive: true, groupMode: .project
        )
        #expect(projectPills.map(\.kind) == [.hideInactive])
        #expect(projectPills.map(\.label) == ["Active Projects"])
        #expect(SidebarActiveFilterPill.pills(
            projects: [api, web], filter: [], unreadOnly: false, hideInactive: true, groupMode: .status
        ).isEmpty)
        #expect(SidebarActiveFilterPill.pills(
            projects: [api, web], filter: [], unreadOnly: true, hideInactive: true, groupMode: .project
        ).map(\.kind) == [.unreadOnly])
    }

    @Test func flatEmptyStateDistinguishesZeroSessionsFromTraySessions() {
        // Non-empty top sections suppress the empty-state note completely.
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: [(.unread, 1), (.read, 5)]
        ) == nil)

        // Truly zero sessions anywhere shows "No sessions yet".
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: []
        ) == .empty)
        #expect(SidebarFlatEmptyState.resolve(groupMode: .status, sections: [])?.text == "No sessions yet")
        #expect(SidebarFlatEmptyState.resolve(groupMode: .todo, sections: []) == .empty)

        // Sessions tucked into Running and/or Read trays in Status view are surfaced clearly.
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: [(.read, 6)]
        )?.text == "All caught up · 6 in Read")
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: [(.running, 2), (.read, 6)]
        )?.text == "All caught up · 2 running, 6 in Read")
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: [(.running, 3)]
        )?.text == "All caught up · 3 running")
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .status,
            sections: [],
            olderCount: 4
        )?.text == "All caught up · 4 in Read")

        // To Do view names Running and Done trays accurately.
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .todo,
            sections: [(.running, 1), (.done, 5)]
        )?.text == "Nothing to do · 1 running, 5 in Done")
        #expect(SidebarFlatEmptyState.resolve(
            groupMode: .todo,
            sections: [],
            olderCount: 3
        )?.text == "Nothing to do · 3 in Done")
    }

    @Test func keyboardNavigationMovesAcrossSectionsSkipsCollapsedAndClampsAtBoundaries() {
        let sections: [(kind: SidebarFlatSectionKind, keys: [String])] = [
            (.pinned, ["p1", "p2"]),
            (.needsYou, ["n1"]),
            (.unread, ["u1", "u2"]),
            (.running, ["r1"]),
            (.read, ["rd1", "rd2", "rd3"]),
        ]

        // Expanded sections + folded Read showing one folded row.
        let expandedKeys = SidebarKeyboardNavigation.visibleFlatKeys(
            sections: sections,
            selectedKey: "n1",
            visibility: .init(
                pinnedCollapsed: false,
                unreadCollapsed: false,
                runningCollapsed: false,
                readCollapsed: true,
                foldedReadKey: "rd2"
            )
        )
        #expect(expandedKeys == ["p1", "p2", "n1", "u1", "u2", "r1", "rd2"])

        // Stepping down traverses across section boundaries and clamps at the end.
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: "p2", in: expandedKeys) == "n1")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: "u2", in: expandedKeys) == "r1")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: "r1", in: expandedKeys) == "rd2")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: "rd2", in: expandedKeys) == "rd2")

        // Stepping up traverses back across sections and clamps at the start.
        #expect(SidebarKeyboardNavigation.targetKey(direction: .up, from: "n1", in: expandedKeys) == "p2")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .up, from: "p1", in: expandedKeys) == "p1")

        // Nil or unknown selection enters from top on Down and bottom on Up.
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: nil, in: expandedKeys) == "p1")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .up, from: nil, in: expandedKeys) == "rd2")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: "missing", in: expandedKeys) == "p1")
        #expect(SidebarKeyboardNavigation.targetKey(direction: .down, from: nil, in: []) == nil)

        // Collapsed sections are skipped, except a currently selected row inside collapsed Pinned/Unread.
        let collapsedKeys = SidebarKeyboardNavigation.visibleFlatKeys(
            sections: sections,
            selectedKey: "u2",
            visibility: .init(
                pinnedCollapsed: true,
                unreadCollapsed: true,
                runningCollapsed: true,
                readCollapsed: true,
                foldedReadKey: nil
            )
        )
        #expect(collapsedKeys == ["n1", "u2"])

        // A pin that needs the user stays in reach.
        #expect(SidebarKeyboardNavigation.visibleFlatKeys(
            sections: sections, selectedKey: nil,
            visibility: .init(pinnedCollapsed: true, needingUser: ["p2"], unreadCollapsed: true, runningCollapsed: true)
        ) == ["p2", "n1"])

        // Expanded Read respects historyLimit while keeping selected row reachable.
        let expandedRead = SidebarKeyboardNavigation.visibleFlatKeys(
            sections: [(.read, ["rd1", "rd2", "rd3", "rd4"])],
            selectedKey: "rd4",
            visibility: .init(readCollapsed: false, historyLimit: 2)
        )
        #expect(expandedRead == ["rd1", "rd2", "rd4"])

        // Projects view skips collapsed folders and deduplicates repeated fork rows.
        let folderKeys = SidebarKeyboardNavigation.visibleFolderKeys(
            folders: [
                ("/a", ["a1", "a2"]),
                ("/b", ["b1", "b2"]),
                ("/c", ["a2", "c1"]),
            ],
            collapsedFolders: ["/b"]
        )
        #expect(folderKeys == ["a1", "a2", "c1"])
    }
}
