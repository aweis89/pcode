import Foundation
import Testing

@testable import Pcode

/// When a total in the title bar lights up (`OutputCounter.swift`).
struct OutputCounterTests {
    private enum Event {
        case total(Int)
        case working(Bool)
    }

    /// Whether each new total lit up, in a session opened at 0 seconds.
    private func news(from total: Int, isWorking: Bool = true, _ events: [(at: TimeInterval, Event)]) -> [Bool] {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var rises = OutputRises(total: total, isWorking: isWorking, now: start)
        return events.compactMap { at, event in
            let now = start.addingTimeInterval(at)
            switch event {
            case .total(let total): return rises.isNews(total, now: now)
            case .working(let isWorking):
                rises.setWorking(isWorking, now: now)
                return nil
            }
        }
    }

    @Test func workThatRaisesTheTotalIsNews() {
        #expect(news(from: 0, [(10, .total(1)), (10.2, .total(3))]) == [true, true])
    }

    @Test func aTotalThatDipsAndComesBackIsNot() {
        #expect(news(from: 0, [(10, .total(3)), (11, .total(2)), (12, .total(3)), (13, .total(4))])
            == [true, false, false, true])
    }

    @Test func openingASessionIsNot() {
        #expect(news(from: 0, isWorking: false, [(20, .total(9))]) == [false])
        #expect(news(from: 0, [(1, .total(9)), (5, .total(10))]) == [false, true])
    }

    @Test func aRecountAsATurnStartsIsNot() {
        #expect(news(from: 3, isWorking: false, [(20, .working(true)), (20.1, .total(4)), (30, .total(5))])
            == [false, true])
    }

    @Test func aTotalThatCatchesUpAfterTheTurnIs() {
        #expect(news(from: 2, [(60, .working(false)), (62, .total(3)), (70, .total(4))]) == [true, false])
    }

    @Test func reconnectingIsNotButANewConversationIs() {
        #expect(news(from: 9, [(30, .total(0)), (30.5, .total(9)), (40, .total(0)), (50, .total(1))])
            == [false, false, false, true])
    }
}
