import Foundation
import Testing

#if canImport(PcodeMobile)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

struct BtwSupportTests {
    @Test func parsePrefixRecognizesBtwAndSide() {
        let bareBtw = BtwText.parsePrefix("/btw")
        #expect(bareBtw.isBtw)
        #expect(bareBtw.argument == "")

        let bareSide = BtwText.parsePrefix("  /SIDE  ")
        #expect(bareSide.isBtw)
        #expect(bareSide.argument == "")

        let withQuestion = BtwText.parsePrefix("/btw why did this fail?\nmore context")
        #expect(withQuestion.isBtw)
        #expect(withQuestion.argument == "why did this fail?\nmore context")

        let normal = BtwText.parsePrefix("/btw2 not a side command")
        #expect(!normal.isBtw)

        let plain = BtwText.parsePrefix("hello /btw world")
        #expect(!plain.isBtw)
    }

    @Test func excerptTruncatesFirstLine() {
        #expect(BtwText.excerpt("  first line  \nsecond line", maxLength: 80) == "first line")
        #expect(BtwText.excerpt("   \n  real line\nthird", maxLength: 80) == "real line")
        #expect(BtwText.excerpt("abcdefghij", maxLength: 6) == "abcde…")
    }

    @Test func referenceFormatsSingleAndMultipleTurns() {
        #expect(BtwText.reference(conversation: "", question: "hi", recordedTurnIDs: ["a1"]) == nil)
        #expect(BtwText.reference(conversation: "s1", question: "hi", recordedTurnIDs: []) == nil)

        let one = BtwText.reference(conversation: "s1", question: "Why?", recordedTurnIDs: ["a1"])
        #expect(one == "> Side thread “Why?” from session `s1`. Read it first with `read_session`, turn `a1`.")

        let two = BtwText.reference(conversation: "s1", question: "Why?", recordedTurnIDs: ["a1", "a2"])
        #expect(two == "> Side thread “Why?” from session `s1`. Read it first with `read_session`, turns in order `a1`, `a2`.")
    }

    @Test func answerPartSplitsUserSteeringQuotesOutsideCodeFences() {
        let answer = """
        First paragraph.

        > **You:** check edge case

        Second paragraph.
        ```markdown
        > **You:** not a steer
        ```
        """
        let parts = BtwAnswerPart.parts(of: answer)
        let userParts = parts.filter(\.isFromUser)
        #expect(userParts.count == 1)
        #expect(userParts[0].text == "check edge case")
        let modelParts = parts.filter { !$0.isFromUser && !$0.isBlank }
        #expect(modelParts.count == 2)
        #expect(modelParts[1].text.contains("> **You:** not a steer"))
    }
}
