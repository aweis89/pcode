import Foundation
import Testing
@testable import Pcode

struct PCodeCommandPaletteTests {
    typealias Palette = PCodeCommandPalette

    private let tabID = UUID()

    private var sources: Palette.Sources {
        Palette.Sources(
            sessions: [
                Palette.Session(id: "s-current", title: "Current work", project: "pcode", detail: nil, isOpen: true),
                Palette.Session(id: "s1", title: "Fix flaky board test", project: "pcode", detail: "2h ago"),
                Palette.Session(id: "s2", title: "Billing export", project: "api", detail: "fix/export"),
            ],
            projects: [
                Palette.Project(path: "/p/pcode", name: "pcode", abbreviatedPath: "~/p/pcode"),
                Palette.Project(path: "/p/api", name: "api", abbreviatedPath: "~/p/api"),
            ],
            tasks: [
                Palette.TaskRow(id: "t-done", projectPath: "/p/pcode", title: "Ship board polish", project: "pcode",
                                done: true),
                Palette.TaskRow(id: "t1", projectPath: "/p/pcode", title: "Board column sorting", project: "pcode"),
            ],
            tabs: [PCodeBrowserPalette.Tab(id: tabID, title: "Grafana dashboards", url: "https://grafana.example")],
            currentSessionID: "s-current")
    }

    private func sections(_ palette: Palette) -> [String] {
        var seen: [String] = []
        for item in palette.items {
            if let section = item.section, seen.last != section { seen.append(section) }
        }
        return seen
    }

    @Test func sessionDetailShowsWorktreeAndAgeWithoutRepeatingEither() {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let hourAgo = now.addingTimeInterval(-3_700)
        #expect(Palette.Session.detail(worktreeName: "pcode-d2a8557e", updated: hourAgo, now: now)
            == "pcode-d2a8557e · 1h")
        #expect(Palette.Session.detail(worktreeName: nil, updated: hourAgo, now: now) == "1h")
        #expect(Palette.Session.detail(worktreeName: "wt", updated: nil, now: now) == "wt")
        #expect(Palette.Session.detail(worktreeName: nil, updated: nil, now: now) == nil)
    }

    @Test func emptyQueryListsRecentSessionsProjectsAndCommandsWithoutTheCurrentSession() {
        let palette = Palette(query: "", sources: sources)
        #expect(sections(palette) == ["Sessions", "Projects", "Commands"])
        #expect(palette.items.first == .session(sources.sessions[1]))
        #expect(!palette.items.contains(.session(sources.sessions[0])))
        #expect(palette.items.filter { $0.section == "Commands" }.count == Palette.limits["Commands"])
        #expect(palette.selection == 0)
    }

    @Test func sessionWorkIsDiscoverableFromLiveEditTerms() {
        for term in ["in progress", "edits"] {
            let results = Palette(query: "> \(term)", sources: sources)
            #expect(results.items.contains(.command(.shortcut(.reviewChanges))))
        }
    }

    @Test func prefixesNarrowTheScope() {
        #expect(Palette.Scope.parse("> board") == (.commands, "board"))
        #expect(Palette.Scope.parse("@") == (.sessions, ""))
        #expect(Palette.Scope.parse("  #sort ") == (.tasks, "sort"))
        #expect(Palette.Scope.parse("/graf") == (.tabs, "graf"))
        #expect(Palette.Scope.parse("board") == (.all, "board"))

        #expect(sections(Palette(query: "#", sources: sources)) == ["Tasks"])
        #expect(sections(Palette(query: "/", sources: sources)) == ["Browser Tabs"])
        #expect(sections(Palette(query: "@", sources: sources)) == ["Sessions", "Projects"])
        // A prefix lists the current session too, and every command.
        #expect(Palette(query: "@", sources: sources).items.contains(.session(sources.sessions[0])))
        let commands = Palette(query: ">", sources: sources).items.filter { $0.section == "Commands" }
        #expect(commands.count == Palette.Command.all.count)
    }

    @Test func exactProjectBeatsCurrentPrefixAndPathMatches() {
        let current = Palette.Project(path: "/p/api-tools", name: "api-tools", abbreviatedPath: "~/p/api-tools")
        let nested = Palette.Project(path: "/p/api/client", name: "client", abbreviatedPath: "~/p/api/client")
        let exact = sources.projects[1]
        let projects = Palette.Sources(projects: [current, nested, exact])
        #expect(Palette(query: "@", sources: projects).selectedItem == .project(current))
        let results = Palette(query: "@ API", sources: projects)
        #expect(results.items.prefix(3) == [.project(exact), .project(current), .project(nested)])
        #expect(results.selectedItem == .project(exact))
    }

    @Test func searchingRanksSectionsByTheirBestMatch() {
        // "board" is a word prefix in a session, a task, and a command: ties keep the section order.
        // Mid-word hits ("Keyboard", "dashboards") put their sections after.
        let palette = Palette(query: "board", sources: sources)
        #expect(sections(palette) == ["Sessions", "Commands", "Tasks", "Settings", "Browser Tabs"])
        // Open tasks before done ones.
        let tasks = palette.items.filter { $0.section == "Tasks" }
        #expect(tasks.first == .task(sources.tasks[1]))
        #expect(palette.items.last == .searchContent("board"))

        // A detail-only match ranks behind a title match.
        let api = Palette(query: "api", sources: sources)
        #expect(api.items.first == .project(sources.projects[1]))
    }

    @Test func commandsAndSettingsNeverMatchFuzzily() {
        // "tb" fuzzily joins "Task board" but must not list it.
        let palette = Palette(query: ">tb", sources: sources)
        #expect(palette.items.isEmpty)
        let settings = Palette(query: ">keyboard", sources: sources)
        #expect(settings.items.contains(.setting(.forPane(.shortcuts))))
    }

    @Test func terminalSpaceCommandsAreSearchable() {
        let palette = Palette(query: "> terminal", sources: sources)
        #expect(palette.items.contains(.command(.shortcut(.showTerminal))))
        #expect(palette.items.contains(.command(.shortcut(.splitTerminal))))
    }

    @Test func commandsListUnboundActionsAndExcludeThePaletteItself() {
        #expect(Palette.Command.all.first == .newSession)
        #expect(Palette.Command.all.contains(.archivedSessions))
        #expect(!Palette.Command.all.contains(.shortcut(.commandPalette)))
        let palette = Palette(query: "archived", sources: sources)
        #expect(palette.items.first == .command(.archivedSessions))
    }

    @Test func returnAndModifiersPickTheAction() {
        var palette = Palette(query: "@billing", sources: sources)
        #expect(palette.action([]) == .openSession("s2", alongside: false))
        #expect(palette.action(.command) == .openSession("s2", alongside: true))
        #expect(palette.modifierHint?.label == "Open Alongside")

        palette = Palette(query: "/graf", sources: sources)
        #expect(palette.action([]) == .switchToTab(tabID, beside: false))
        #expect(palette.action(.option) == .switchToTab(tabID, beside: true))

        palette = Palette(query: "#sorting", sources: sources)
        #expect(palette.action([]) == .openTask(projectPath: "/p/pcode", id: "t1"))

        // The project's name beats the session whose folder is "api".
        palette = Palette(query: "@api", sources: sources)
        #expect(palette.selectedItem == .project(sources.projects[1]))
        #expect(palette.action([]) == .newSession(inProject: "/p/api"))
        #expect(palette.returnHintLabel == "New Session")

        palette = Palette(query: "zzzz-nothing", sources: sources)
        #expect(palette.items == [.searchContent("zzzz-nothing")])
        #expect(palette.action([]) == .searchContent("zzzz-nothing"))
    }

    @Test func moveWrapsAround() {
        var palette = Palette(query: "#", sources: sources)
        #expect(palette.items.count == 2)
        palette.move(-1)
        #expect(palette.selection == 1)
        palette.move(1)
        #expect(palette.selection == 0)
    }

    @Test func scoreRewardsTitleWordPrefixes() {
        let terms = PCodePickMatch.terms("exp")
        #expect(Palette.score(terms, title: "Billing export", details: []) == 0)
        #expect(Palette.score(terms, title: "Billing", details: ["export"]) == 2)
        #expect(Palette.score(terms, title: "Billing", details: []) == nil)
        #expect(Palette.score([], title: "anything", details: []) == 0)
    }

    @Test func findsOpenTerminalsByTitleOrPath() {
        let termID = UUID()
        var s = sources
        s.terminals = [
            .init(id: termID, title: "rails server", path: "~/p/acme", project: "acme"),
        ]
        let palette = Palette(query: "rails", sources: s)
        #expect(palette.items.contains(.terminal(s.terminals[0])))
        #expect(palette.action([]) == .switchToTerminal(termID))
    }
}
