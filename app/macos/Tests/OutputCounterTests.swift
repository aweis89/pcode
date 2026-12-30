import Foundation
import Testing

@testable import Pcode

/// When a total in the title bar lights up (`OutputCounter.swift`).
struct OutputCounterTests {
    private struct Step {
        let at: TimeInterval
        let total: Int
        var isWorking = true
    }

    /// Whether each step lit the total.
    private func news(from total: Int, stoppedAt: TimeInterval? = nil, _ steps: [Step]) -> [Bool] {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var rises = OutputRises(total: total, now: start)
        if let stoppedAt { rises.stoppedWorking(now: start.addingTimeInterval(stoppedAt)) }
        return steps.map { rises.isNews($0.total, isWorking: $0.isWorking, now: start.addingTimeInterval($0.at)) }
    }

    @Test func workThatRaisesTheTotalIsNews() {
        let steps = [
            Step(at: 10, total: 1), Step(at: 10.2, total: 3), Step(at: 11, total: 2), Step(at: 12, total: 3),
        ]
        #expect(news(from: 0, steps) == [true, true, false, true])
    }

    @Test func openingASessionIsNot() {
        #expect(news(from: 0, [Step(at: 20, total: 9, isWorking: false)]) == [false])
        #expect(news(from: 0, [Step(at: 1, total: 9), Step(at: 5, total: 10)]) == [false, true])
    }

    @Test func aTotalThatCatchesUpAfterTheTurnIs() {
        let steps = [Step(at: 62, total: 3, isWorking: false), Step(at: 70, total: 4, isWorking: false)]
        #expect(news(from: 2, stoppedAt: 60, steps) == [true, false])
    }

    @Test func reconnectingIsNotButANewConversationIs() {
        let steps = [
            Step(at: 30, total: 0), Step(at: 30.5, total: 9), Step(at: 40, total: 0), Step(at: 50, total: 1),
        ]
        #expect(news(from: 9, steps) == [false, false, false, true])
    }
}
