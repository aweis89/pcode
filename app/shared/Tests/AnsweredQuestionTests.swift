import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

struct AnsweredQuestionTests {
    @Test func roundTripsSinglePickedWithHeader() {
        let items = [
            AnsweredQuestion(header: "Store", question: "Which store should the cache use?", picked: ["SQLite"]),
        ]
        let wire = AnsweredQuestion.format(items)
        #expect(wire == "[Store] Which store should the cache use?\n→ ✓ SQLite")
        #expect(AnsweredQuestion.parse(wire) == items)
    }

    @Test func roundTripsMixedTypedPickedAndSkipped() {
        let items = [
            AnsweredQuestion(
                header: "Idle sessions",
                question: "What should happen?",
                typed: "let's do #2\n\nand mention Done in parens"
            ),
            AnsweredQuestion(header: "Checks", question: "Which checks?", picked: ["Lint", "Types"]),
            AnsweredQuestion(header: "Rollout", question: "Ship now?", skipped: true),
            AnsweredQuestion(header: "", question: "Anything else?", picked: ["Notify"], typed: "Ping #eng"),
        ]
        let wire = AnsweredQuestion.format(items)
        #expect(AnsweredQuestion.parse(wire) == items)
    }

    @Test func parsesLegacyMultiQuestionAnswers() {
        let legacy = """
        Today a session moves to Done by itself after 3 quiet days. What should happen? → let's do #2
        Should I build it as mocked up? → Yes, Mac and iOS
        Roll it out now? → No preference, use your judgment
        """
        let parsed = AnsweredQuestion.parse(legacy)
        #expect(parsed == [
            AnsweredQuestion(question: "Today a session moves to Done by itself after 3 quiet days. What should happen?", typed: "let's do #2"),
            AnsweredQuestion(question: "Should I build it as mocked up?", typed: "Yes, Mac and iOS"),
            AnsweredQuestion(question: "Roll it out now?", skipped: true),
        ])
    }

    @Test func ignoresOrdinaryPromptsAndMappings() {
        #expect(AnsweredQuestion.parse("Rename foo → bar") == nil)
        #expect(AnsweredQuestion.parse("foo → bar\nbaz → qux") == nil)
        #expect(AnsweredQuestion.parse("Just a normal prompt\nwith two lines") == nil)
        #expect(AnsweredQuestion.parse("[Note] Something\nnormal second line") == nil)
        #expect(AnsweredQuestion.parse("Fix parser bug\n→ crashes on empty input") == nil)
    }

    @Test func roundTripsTypedTextStartingWithCheckmarkAndBlankLinesWithTrimmedSpaces() {
        let items = [
            AnsweredQuestion(
                header: "Review",
                question: "How does it look?",
                typed: "✓ step 1\n\nstep 2"
            ),
        ]
        let wire = AnsweredQuestion.format(items)
        #expect(AnsweredQuestion.parse(wire) == items)
        // Even if copy/edit strips trailing spaces from blank continuation lines, parse still recovers it.
        let stripped = wire.replacingOccurrences(of: "\n  \n", with: "\n\n")
        #expect(AnsweredQuestion.parse(stripped) == items)
    }

    @Test func handlesArrowInsideLegacyQuestion() {
        let legacy = "Should we move old → new? → Yes\nKeep tests? → Always"
        let parsed = AnsweredQuestion.parse(legacy)
        #expect(parsed?.first?.question == "Should we move old → new?")
        #expect(parsed?.first?.typed == "Yes")
    }
}
