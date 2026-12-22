import Foundation
import Testing
@testable import Pcode

/// Bare `/browser` is the app's tab picker (share and stop); the host's modes still run
/// when typed, but nothing in the app offers them.
struct PCodeBrowserShareTests {
    typealias Picker = PCodeBrowserSharePicker
    typealias Status = PCodeBrowserShareStatus

    static let modes = ["pane", "launch", "attach", "off", "status"]
    static let host = PCodeCommand(
        "/browser", "A real browser the model can drive", arguments: modes,
        argumentDescriptions: ["attach": "Drive your open Chrome"])

    // MARK: Routing

    @Test func bareBrowserOpensThePicker() {
        for line in ["/browser", "/browser   ", "  /browser"] {
            #expect(PCodeNativeCommands.route(for: line) == .action(.browser), "\(line)")
            #expect(PCodeCommandCatalog().handling(for: line.trimmingCharacters(in: .whitespaces)) == .native, "\(line)")
        }
    }

    @Test func typedBrowserModesStillGoToTheHost() {
        for line in Self.modes.map({ "/browser \($0)" }) {
            #expect(PCodeNativeCommands.route(for: line) == nil, "\(line)")
            #expect(PCodeCommandCatalog().handling(for: line) == .session, "\(line)")
        }
    }

    // MARK: Discoverability

    @Test func menuShowsOnlyBareBrowser() {
        let catalog = PCodeCommandCatalog(snapshot: .init(commands: [Self.host]))
        let shown = catalog.find("/browser")
        #expect(shown?.description == PCodeCommandCatalog.browserDescription)
        #expect(shown?.arguments == [])
        #expect(shown?.argumentDescriptions == [:])
        #expect(shown?.handling == .session)
        #expect(catalog.completions(before: "/brow").map(\.text) == ["/browser"])
        #expect(catalog.completions(before: "/browser ").isEmpty)
        #expect(catalog.completions(before: "/browser a").isEmpty)
    }

    @Test func dynamicSnapshotArgumentsAreHidden() {
        let catalog = PCodeCommandCatalog(snapshot: .init(commands: [Self.host], arguments: ["/browser": Self.modes]))
        #expect(catalog.completions(before: "/browser ").isEmpty)
        #expect(catalog.completions(before: "/browser p").isEmpty)
    }

    @Test func helpNamesNoModes() {
        let catalog = PCodeCommandCatalog(snapshot: .init(commands: [Self.host]))
        let browser = PCodeNativeCommands.helpGroups(catalog).flatMap(\.commands).filter { $0.name == "/browser" }
        #expect(browser.count == 1)
        for command in browser {
            #expect(command.arguments.isEmpty)
            #expect(!command.description.lowercased().contains("mode"))
            for mode in Self.modes {
                #expect(!command.description.contains("/browser \(mode)"), "\(mode)")
            }
        }
    }

    @Test func noPaneFallbackNamesNoModes() {
        let message = Picker.noPaneMessage
        #expect(message.contains("/browser"))
        for mode in Self.modes {
            #expect(!message.contains("/browser \(mode)"), "\(mode)")
        }
    }

    @Test func idleTipsOfferBareBrowser() {
        let attach = "Run `/browser attach` to let me drive your open Chrome"
        #expect(PCodeStripIdle.nativeTips([attach, "Ask me"]) == [PCodeStripIdle.browserTip, "Ask me"])
        #expect(PCodeStripIdle.browserTip.contains("`/browser`"))
        // Tips that don't name a mode pass through unchanged.
        let ask = "Ask me to test a page: I can drive your browser"
        #expect(PCodeStripIdle.nativeTips([ask]) == [ask])

        var state = PCodeHostClientState()
        state.applySession(["session_title": "", "tips": [attach]])
        #expect(state.stripIdle == .tips([PCodeStripIdle.browserTip]))
    }

    // MARK: Status

    @Test func statusFollowsTheHost() {
        #expect(Status.resolve(hostEnabled: false, pending: nil, failure: nil) == .off)
        #expect(Status.resolve(hostEnabled: true, pending: nil, failure: nil) == .on)
        #expect(Status.resolve(hostEnabled: false, pending: nil, failure: "nope") == .failed("nope"))
        // A later push that turned it on beats a stale refusal.
        #expect(Status.resolve(hostEnabled: true, pending: nil, failure: "nope") == .on)
        #expect(Status.resolve(hostEnabled: true, pending: false, failure: nil) == .pending(enabling: false))
    }

    @Test func replyDecidesFailure() {
        #expect(Status.failure(result: ["ok": true, "enabled": true], error: nil, wanted: true) == nil)
        #expect(Status.failure(result: ["ok": true], error: nil, wanted: false) == nil)
        #expect(Status.failure(result: ["ok": false, "enabled": false, "error": "Another browser is already open"],
                               error: nil, wanted: true) == "Another browser is already open")
        // `ok` without the state asked for is still a failure.
        #expect(Status.failure(result: ["ok": true, "enabled": false], error: nil, wanted: true) != nil)
        #expect(Status.failure(result: nil, error: "closed", wanted: true) == "closed")
        #expect(Status.failure(result: nil, error: nil, wanted: true) != nil)
    }

    // MARK: Picker

    private func candidate(
        _ title: String, here: Bool = false, active: Bool = false, session: String? = nil, priority: Int = 2
    ) -> Picker.Candidate {
        Picker.Candidate(
            id: UUID(), title: title, url: "https://\(title.lowercased()).example/", profileName: "Work",
            sessionName: session, isHere: here, isShared: active, priority: priority)
    }

    private func items(_ list: [String: Any]) -> [[String: Any]] { list["items"] as? [[String: Any]] ?? [] }

    @Test func thisSessionsTabsComeFirstAndSharedIsMarked() {
        let other = candidate("Other", session: "Fix login", priority: 2)
        let project = candidate("Project", priority: 1)
        let shared = candidate("Shared", here: true, active: true, priority: 0)
        let list = Picker.list([other, project, shared], status: .on)
        let rows = items(list)
        #expect(rows.compactMap { $0["label"] as? String } == ["Shared", "Project", "Other", "New tab", "Stop sharing"])
        #expect(rows[0]["marker"] as? String == "current")
        #expect((rows[0]["detail"] as? String)?.hasPrefix("Shared") == true)
        #expect((rows[2]["detail"] as? String)?.hasPrefix("In Fix login") == true)
        #expect(list["selected"] as? String == shared.id.uuidString)
        #expect((list["header"] as? String)?.contains("Shared") == true)
    }

    @Test func offMarksNothingAndOffersNoStop() {
        let here = candidate("Here", here: true, active: true, priority: 0)
        let list = Picker.list([here], status: .off)
        let rows = items(list)
        #expect(rows.allSatisfy { ($0["marker"] as? String) == "" })
        #expect(!rows.contains { $0["id"] as? String == Picker.stopID })
        #expect((rows[0]["detail"] as? String)?.hasPrefix("In this session") == true)
        #expect((list["header"] as? String)?.hasPrefix("Not shared") == true)
    }

    @Test func failureShowsInTheHeader() {
        let list = Picker.list([], status: .failed("Side-pane browser is unavailable on remote hosts."))
        #expect(list["header"] as? String == "Sharing failed: Side-pane browser is unavailable on remote hosts.")
        #expect(items(list).compactMap { $0["id"] as? String } == [Picker.newTabID])
    }

    @Test func externalChromeOffersOnlyDisconnect() {
        #expect(PCodeBrowserExternal.decode(["active": false, "attached": true]) == nil)
        #expect(PCodeBrowserExternal.decode(nil) == nil)
        #expect(PCodeBrowserExternal.decode(["active": true]) == .init(attached: false))

        var state = PCodeHostClientState()
        state.applySession(["browser_external": ["active": true, "attached": true]])
        #expect(state.browserExternal == .init(attached: true))
        state.applySession(["browser_external": ["active": false, "attached": false]])
        #expect(state.browserExternal == nil)

        let managed = Picker.externalList(.init(attached: false))
        let rows = items(managed)
        #expect(rows.compactMap { $0["id"] as? String } == [Picker.disconnectExternalID])
        #expect(rows[0]["label"] as? String == "Disconnect external browser")
        #expect((rows[0]["detail"] as? String)?.contains("may close") == true)
        #expect((managed["header"] as? String)?.contains("external Chrome") == true)
        // The host mode it dispatches is never shown.
        #expect(!rows.contains { ($0["label"] as? String)?.contains("/browser") == true })
        let attached = items(Picker.externalList(.init(attached: true)))
        #expect((attached[0]["detail"] as? String)?.contains("stays open") == true)
        #expect(Picker.choice(for: Picker.disconnectExternalID) == .disconnectExternal)
        #expect(Picker.disconnectExternalCommand == "/browser off")
    }

    @Test func choicesDecode() {
        let id = UUID()
        #expect(Picker.choice(for: id.uuidString) == .share(id))
        #expect(Picker.choice(for: Picker.newTabID) == .shareNewTab)
        #expect(Picker.choice(for: Picker.stopID) == .stop)
        #expect(Picker.choice(for: nil) == nil)
        #expect(Picker.choice(for: "garbage") == nil)
    }

    @Test func outcomeMessages() {
        #expect(Picker.outcomeMessage(nil, title: "Docs", enabling: true) == "Shared Docs with this session.")
        #expect(Picker.outcomeMessage("busy", title: "Docs", enabling: true) == "Couldn't share Docs: busy")
        // Sharing the tab isn't the page's approval, so the toast can't stop at "Shared".
        #expect(Picker.outcomeMessage(nil, title: "Docs", enabling: true, asksPerPage: true).contains("choose Allow"))
        #expect(Picker.outcomeMessage(nil, title: "", enabling: false) == "Stopped sharing the browser.")
        #expect(Picker.outcomeMessage(nil, title: "Docs", enabling: true, alreadyShared: true)
            == "Docs is already shared with this session.")
        #expect(Picker.header(.on, shared: []).contains("no tab is shared"))
    }

    @Test func multipleSharedTabsAreAllMarkedInPicker() {
        let first = candidate("Docs", here: true, active: true, priority: 0)
        let second = candidate("App", here: true, active: true, priority: 0)
        let unshared = candidate("Notes", here: true, active: false, priority: 0)
        let list = Picker.list([first, second, unshared], status: .on)
        let rows = items(list)
        #expect(rows[0]["marker"] as? String == "current")
        #expect(rows[1]["marker"] as? String == "current")
        #expect(rows[2]["marker"] as? String == "")
        #expect((rows[0]["detail"] as? String)?.hasPrefix("Shared") == true)
        #expect((rows[1]["detail"] as? String)?.hasPrefix("Shared") == true)
        #expect((rows[2]["detail"] as? String)?.hasPrefix("In this session") == true)
        #expect((list["header"] as? String)?.contains("2 tabs") == true)
        #expect((list["header"] as? String)?.contains("Docs and 1 other") == true)
    }

    @Test @MainActor func shareCandidatesMarkEveryAllowedTabEvenWhenInactive() async {
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let session = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", requiresTabConsent: true, settings: settings)
        let global = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        defer { session.teardown(); global.teardown() }
        let registry = PCodeBrowserRegistry(file: nil)
        let paneID = UUID()
        registry.sync(global: global, sessions: [(paneID, { "Work" }, session)])

        let first = session.newTab()
        let second = session.newTab()
        let third = session.newTab()
        first.pageTitle = "First"
        second.pageTitle = "Second"
        third.pageTitle = "Third"
        session.setAgentAllowed(true, for: first)
        session.setAgentAllowed(true, for: second)
        session.selectTab(third.id)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        let candidates = registry.shareCandidates(for: session, sessionID: paneID, projectPath: "/tmp/demo")
        let sharedIDs = Set(candidates.filter(\.isShared).map(\.id))
        #expect(sharedIDs == [first.id, second.id])

        let list = Picker.list(candidates, status: .on)
        let markedIDs = Set(items(list).filter { ($0["marker"] as? String) == "current" }.compactMap { $0["id"] as? String })
        #expect(markedIDs == [first.id.uuidString, second.id.uuidString])
    }
}
