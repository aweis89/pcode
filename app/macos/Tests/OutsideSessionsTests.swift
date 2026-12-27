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
        #expect((items[0]["detail"] as? String)?.hasPrefix("Claude Code · ") == true)
        #expect((items[0]["detail"] as? String)?.hasSuffix(" · main") == true)
        #expect((list["header"] as? String)?.contains("Grok Build did not answer") == true)
    }
}
