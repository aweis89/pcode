import Foundation
import Testing

@testable import Pcode

struct OutsideSessionsTests {
    private func session(_ ref: String, imported: String = "") -> OutsideSession {
        OutsideSession(
            ref: ref, label: "Claude Code", title: "Fix the parser", branch: "main",
            updated: 1_000, imported: imported)
    }

    /// A login shell prints its own lines first.
    @Test func readsTheLastLineOfTheAnswer() throws {
        let line = #"{"sessions": [{"ref": "claude:1", "tool": "claude", "label": "Claude Code", "title": "Fix the parser", "cwd": "/a", "branch": "main", "updated": 1000.0, "imported": ""}], "unreachable": ["Grok Build"]}"#
        let answer = OutsideSessions.answer(
            OutsideSessions.Listing.self, status: 0, output: "Welcome\n\(line)\n")
        #expect(try answer.get() == .init(sessions: [session("claude:1")], unreachable: ["Grok Build"]))
    }

    @Test func saysWhatPcodeSaidWentWrong() {
        func message(status: Int32, _ output: String) -> String? {
            guard case .failure(let failure) = OutsideSessions.answer(
                OutsideSessions.Listing.self, status: status, output: output) else { return nil }
            return failure.message
        }
        #expect(message(status: 1, #"{"error": "It is gone."}"#) == "It is gone.")
        #expect(message(status: 0, "nonsense") == "Could not read your other tools' sessions.")
    }

    @Test func theListMarksCopiesAndNamesToolsThatDidNotAnswer() throws {
        let list = OutsideSessions.pickList(
            .init(sessions: [session("claude:1"), session("claude:2", imported: "abc")],
                  unreachable: ["Grok Build"]),
            now: Date(timeIntervalSince1970: 4_600))
        let items = try #require(list["items"] as? [[String: Any]])
        #expect(items.map { $0["id"] as? String } == ["claude:1", "claude:2"])
        #expect(items.map { $0["marker"] as? String } == ["", "imported"])
        #expect(items[0]["detail"] as? String == "Claude Code · 1h · main")
        #expect((list["header"] as? String)?.contains("Grok Build did not answer") == true)
    }

    @Test func aListStillFillingKeepsWhatWasTypedAndSaysSo() {
        let list = OutsideSessions.pickList(
            .init(sessions: [session("codex:1")], unreachable: []), isComplete: false,
            query: "pars", selected: "codex:1")
        #expect(list["query"] as? String == "pars")
        #expect(list["selected"] as? String == "codex:1")
        #expect(list["header"] as? String == "Looking in your other tools…")
    }

    @Test func theOfferNamesTheToolWhenThereIsOnlyOne() {
        let codex = OutsideSession(
            ref: "codex:1", label: "Codex", title: "", branch: "", updated: 0, imported: "")
        #expect(OutsideSessionsOffer.title([session("claude:1")]) == "Continue from Claude Code")
        #expect(OutsideSessionsOffer.title([session("claude:1"), codex]) == "Continue from another tool")
        #expect(codex.age() == nil)
    }

    @Test func everyToolHasALogo() {
        for tool in ["claude", "codex", "antigravity", "grok"] {
            #expect(ProviderLogo(provider: tool) != nil, "\(tool)")
        }
    }

    @Test func aSessionIsCopiedOnceHoweverOftenItIsAskedFor() {
        var made = 0
        var finish: OutsideCopies.Completion?
        let copies = OutsideCopies { _, _, _, completion in
            made += 1
            finish = completion
        }
        var opened: [String] = []
        let ask = { copies.start("claude:1", project: "/a", model: "") { opened.append((try? $0.get()) ?? "failed") } }
        ask()
        ask()
        #expect(made == 1 && copies.isCopying("claude:1"))
        finish?(.success("new"))
        // Until the app can open it, asking again gives the same copy.
        ask()
        #expect(made == 1 && opened == ["new", "new", "new"] && copies.isCopying("claude:1"))
        copies.settled("claude:1")
        #expect(!copies.isCopying("claude:1"))
        ask()
        finish?(.failure(.init(message: "Gone.")))
        #expect(made == 2 && opened.last == "failed" && !copies.isCopying("claude:1"))
    }

    @Test func aRowBeingCopiedIsShownEvenWhereOnlyOneFits() {
        let all = ["claude:1", "claude:2", "claude:3", "claude:4"].map { session($0) }
        func shown(_ limit: Int, _ copying: String?) -> [String] {
            OutsideSessionsOffer.shown(all, limit: limit, copying: copying).map(\.ref)
        }
        #expect(shown(3, nil) == ["claude:1", "claude:2", "claude:3"])
        #expect(shown(3, "claude:2") == ["claude:1", "claude:2", "claude:3"])
        #expect(shown(1, "claude:3") == ["claude:3"])
    }

    @Test func aListThatFailedSaysWhyRatherThanThatThereIsNothing() {
        let list = OutsideSessions.pickList(
            .init(sessions: [], unreachable: []), problem: "Could not read them.")
        #expect(list["header"] as? String == "Could not read them.")
        #expect(list["empty"] as? String == "Nothing to show.")
    }
}
