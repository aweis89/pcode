import Testing
@testable import Pcode

/// The title bar's session card: its text, and which of its cards a request opens.
struct SessionInfoCardTests {
    @Test func modelNamesItsEffort() {
        #expect(SessionInfoCard.modelSummary(model: "", effort: "high") == nil)
        #expect(SessionInfoCard.modelSummary(model: "opus", effort: "") == "opus")
        #expect(SessionInfoCard.modelSummary(model: "opus", effort: "high") == "opus · high")
    }

    @Test func instructionPathsReadAsTheSessionSeesThem() {
        func shown(_ path: String) -> String {
            SessionInfoCard.displayPath(path, sessionDirectory: "/Users/me/p/app", home: "/Users/me")
        }
        #expect(shown("/Users/me/p/app/docs/AGENTS.md") == "docs/AGENTS.md")
        #expect(shown("/Users/me/AGENTS.md") == "~/AGENTS.md")
        #expect(shown("/etc/agents/AGENTS.md") == "/etc/agents/AGENTS.md")
        // A sibling whose name starts the same is not inside the session's directory.
        #expect(shown("/Users/me/p/app2/AGENTS.md") == "~/p/app2/AGENTS.md")
    }

    @Test func serversSayWhatIsWrongOnlyWhenSomethingIs() {
        var mcp = MCPState()
        #expect(SessionInfoCard.problem(in: mcp) == nil)
        mcp.configError = "line 3"
        #expect(SessionInfoCard.problem(in: mcp) == "mcp.json has an error")
    }

    @Test func onlySessionCardsBelongToTheTitleBar() {
        typealias Popover = ComposerSession.PendingPopover
        #expect(Popover.info.titleCard == .info)
        #expect(Popover.sandbox.titleCard == .sandbox)
        #expect(Popover.mcp.titleCard == .mcp)
        #expect(Popover.model.titleCard == nil && Popover.file.titleCard == nil)
    }

    @Test func thinkingIsPinnedUntilSomeoneUnpinsIt() {
        var pins = SessionTitlePins.standard
        #expect(pins.shown(hasMCP: true) == [.thinking])
        pins.toggle(.thinking)
        // Unpinning everything is a choice, saved apart from never having chosen.
        #expect(pins.rawValue == "")
        #expect(SessionTitlePins(rawValue: "").shown(hasMCP: true).isEmpty)
    }

    @Test func pinsKeepTheirOrderAndSurviveSaving() {
        var pins = SessionTitlePins.standard
        pins.toggle(.mcp)
        pins.toggle(.access)
        let saved = SessionTitlePins(rawValue: pins.rawValue)
        #expect(saved == pins)
        #expect(saved.shown(hasMCP: true) == [.access, .thinking, .mcp])
        // Without servers there is nothing for its button to open.
        #expect(saved.shown(hasMCP: false) == [.access, .thinking])
        #expect(SessionTitlePins(rawValue: "thinking,gone") == .standard)
    }
}
