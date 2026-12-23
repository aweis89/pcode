import CoreGraphics
import Foundation
import Testing
@testable import Pcode

/// Where jumps land, over rows that are only numbers.
struct PCodeTranscriptPlacesTests {
    private typealias Places = PCodeTranscriptPlaces

    private static func prompt(_ id: String, isSide: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(id: id, payload: .prompt(label: "", text: "Do it", isSide: isSide))
    }

    private static let rows = [
        prompt("p1"), PCodeTranscriptItem(id: "m1", kind: .prose, plainText: "One"),
        prompt("side", isSide: true),
        prompt("p2"), PCodeTranscriptItem(id: "m2", kind: .prose, plainText: "Two"),
    ]

    /// Rows 100 points apart.
    private static func top(_ index: Int) -> CGFloat? { index < 50 ? CGFloat(index) * 100 : nil }

    private static func turns(_ ids: String...) -> Places {
        let places = Places()
        for (index, id) in ids.enumerated() { places.noteTurn(id, at: index * 10) }
        return places
    }

    private static func land(
        _ places: Places, answer: Int? = nil, dividerRow: Int? = 3, dividerY: CGFloat? = 300,
        contentHeight: CGFloat = 5000
    ) -> String? {
        let landing = places.takeNewLanding(
            answer: { answer.map { ("m", $0) } }, dividerRow: dividerRow, dividerY: dividerY,
            contentHeight: contentHeight, viewportHeight: 500)
        switch landing {
        case .answer(let id, let index): return "\(id)@\(index)"
        case .divider: return "divider"
        case nil: return nil
        }
    }

    // MARK: Turns

    @Test func theTurnBeingReadIsTheLastOneAboveTheProbe() {
        let places = Self.turns("a", "b", "c")
        func turn(at y: CGFloat, isAtBottom: Bool = false) -> String? {
            places.turn(isAtBottom: isAtBottom, probeY: y, rowTop: Self.top)
        }
        #expect(turn(at: -50) == "a")
        #expect(turn(at: 999) == "a")
        #expect(turn(at: 1000) == "b")
        #expect(turn(at: 9000) == "c")
        #expect(turn(at: 0, isAtBottom: true) == "c")
        #expect(places.row(ofTurn: "b") == 10)
        #expect(places.row(ofTurn: "z") == nil)
        places.turnsCleared()
        #expect(turn(at: 1000) == nil)
        #expect(turn(at: 1000, isAtBottom: true) == nil)
    }

    @Test func aTurnIsReportedOnceUnlessForgotten() {
        let places = Places()
        #expect(!places.show(turn: nil))
        #expect(places.show(turn: "a"))
        #expect(!places.show(turn: "a"))
        places.forgetShownTurn()
        #expect(places.show(turn: "a"))
        #expect(places.show(turn: nil))
    }

    // MARK: The divider

    @Test func theDividerIsAboveTheFirstRowNotSeen() {
        let places = Places()
        places.opened(seen: .init(prompts: 1, complete: true), scroll: false, preferAnswer: false, previous: nil)
        places.rowsLoaded(Self.rows, rescroll: false)
        // A side question is not one of the conversation's prompts.
        #expect(places.firstNewRowID == "p2")
        #expect(!places.isNewLandingPending)
        places.rowsLoaded([], rescroll: true)
        #expect(places.firstNewRowID == nil)
        #expect(!places.isNewLandingPending) // it never asked to scroll
    }

    @Test func openingLandsOnTheDividerOnce() {
        let places = Places()
        places.opened(seen: .init(prompts: 1, complete: true), scroll: true, preferAnswer: false, previous: nil)
        // History is still loading.
        #expect(Self.land(places, dividerRow: nil, dividerY: nil) == nil)
        #expect(places.isNewLandingPending)
        #expect(Self.land(places) == "divider")
        #expect(Self.land(places) == nil)
        places.rowsLoaded(Self.rows, rescroll: true)
        #expect(Self.land(places) == "divider")
        // The reader going somewhere of their own ends it for good.
        places.dropNewLanding()
        places.rowsLoaded(Self.rows, rescroll: true)
        #expect(Self.land(places) == nil)
    }

    @Test func whatFitsBelowTheDividerNeedsNoScroll() {
        let places = Places()
        places.opened(seen: .init(prompts: 1, complete: true), scroll: true, preferAnswer: false, previous: nil)
        #expect(Self.land(places, contentHeight: 600) == nil)
        #expect(!places.isNewLandingPending)
    }

    @Test func anUnreadAnswerWinsOverTheDivider() {
        func places(preferAnswer: Bool = true) -> Places {
            let places = Places()
            places.opened(
                seen: .init(prompts: 1, complete: true), scroll: true, preferAnswer: preferAnswer, previous: nil)
            return places
        }
        #expect(Self.land(places(), answer: 4) == "m@4")
        #expect(Self.land(places(), answer: 2) == "divider") // read before
        #expect(Self.land(places(), answer: nil) == "divider") // still being written
        #expect(Self.land(places(preferAnswer: false), answer: 4) == "divider")
        #expect(Self.land(places(), answer: 0, dividerRow: nil, dividerY: nil) == "m@0")
    }

    @Test func goingBackPrefersTheExactSpotToTheDivider() {
        let places = Self.turns("a", "b")
        func back(_ previous: PCodeTranscriptPosition?, dividerY: CGFloat? = 300) -> CGFloat? {
            places.opened(seen: nil, scroll: false, preferAnswer: false, previous: previous)
            return places.previousTop(dividerY: dividerY, rowTop: Self.top)
        }
        #expect(back(.turn("b", offset: 40)) == 1040)
        #expect(back(.turn("gone", offset: 40)) == 286)
        #expect(back(.bottom) == 286)
        #expect(back(nil, dividerY: nil) == nil)
    }

    // MARK: Jumps waiting for a size

    @Test func aWaitingJumpIsMadeOnceOrDropped() {
        let places = Places()
        places.awaitMatch(inRow: "m1")
        #expect(places.takeMatchRow() == "m1")
        #expect(places.takeMatchRow() == nil)

        places.awaitMatch(inRow: "m1")
        places.awaitAnswer()
        #expect(places.isAnswerLandingPending)
        places.dropAnswerLanding()
        #expect(!places.isAnswerLandingPending)
        places.awaitAnswer()
        places.dropPendingJumps()
        #expect(places.takeMatchRow() == nil)
        #expect(!places.isAnswerLandingPending)
    }
}
