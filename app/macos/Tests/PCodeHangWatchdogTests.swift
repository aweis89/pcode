import Foundation
import Testing
@testable import Ghostty

struct PCodeHangWatchdogTests {
    /// Ticks once a second from `start` through `end`, returning every action that was not `.none`.
    private func tick(_ detector: inout PCodeHangDetector, from start: Int, through end: Int)
        -> [PCodeHangDetector.Action] {
        (start...end).map { detector.tick(at: TimeInterval($0)) }.filter { $0 != .none }
    }

    @Test func answeredHeartbeatsNeverSample() {
        var detector = PCodeHangDetector()
        for second in 0..<120 {
            #expect(detector.tick(at: TimeInterval(second)) == .heartbeat)
            #expect(detector.acked(at: TimeInterval(second) + 0.01) == .none)
        }
    }

    @Test func samplesOnceAtTheThresholdAndOnceMoreAtThirtySeconds() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0) == .heartbeat)
        #expect(tick(&detector, from: 1, through: 4).isEmpty)
        #expect(detector.tick(at: 5) == .sample(1))
        #expect(tick(&detector, from: 6, through: 29).isEmpty)
        #expect(detector.tick(at: 30) == .sample(2))
        #expect(tick(&detector, from: 31, through: 300).isEmpty)
    }

    @Test func recoveryReportsTheDurationAndRearms() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0) == .heartbeat)
        #expect(tick(&detector, from: 1, through: 7) == [.sample(1)])
        #expect(detector.acked(at: 7.5) == .recovered(duration: 7.5, samples: 1))
        #expect(detector.acked(at: 7.6) == .none)

        #expect(detector.tick(at: 8) == .heartbeat)
        #expect(tick(&detector, from: 9, through: 40) == [.sample(1), .sample(2)])
        #expect(detector.acked(at: 41) == .recovered(duration: 33, samples: 2))
    }

    @Test func shortStallIsNotReported() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0) == .heartbeat)
        #expect(tick(&detector, from: 1, through: 4).isEmpty)
        #expect(detector.acked(at: 4.9) == .none)
        #expect(detector.tick(at: 5) == .heartbeat)
    }

    @Test func lateTickIsAClockGapNotAHang() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0) == .heartbeat)
        #expect(detector.tick(at: 1) == .none)
        // The watchdog itself was not scheduled for an hour (suspended, or a clock that slept).
        #expect(detector.tick(at: 3601) == .none)
        #expect(tick(&detector, from: 3602, through: 3605).isEmpty)
        #expect(detector.acked(at: 3605.5) == .none)

        // A hang that outlasts the gap is measured from the gap's end.
        #expect(detector.tick(at: 3606) == .heartbeat)
        #expect(detector.tick(at: 3706) == .none)
        #expect(tick(&detector, from: 3707, through: 3710).isEmpty)
        #expect(detector.tick(at: 3711) == .sample(1))
    }

    @Test func timerLeewayDoesNotDelayTheSample() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0.08) == .heartbeat)
        #expect(detector.tick(at: 4.0) == .none)
        #expect(detector.tick(at: 5.0) == .sample(1))
    }

    @Test func gapDuringAHangNeverAllowsAThirdSample() {
        var detector = PCodeHangDetector()
        #expect(detector.tick(at: 0) == .heartbeat)
        #expect(tick(&detector, from: 1, through: 6) == [.sample(1)])
        #expect(detector.tick(at: 100) == .none)
        #expect(tick(&detector, from: 101, through: 200) == [.sample(2)])
        #expect(detector.acked(at: 201) == .recovered(duration: 201, samples: 2))
    }

    @Test func pruningKeepsTheNewestSamples() {
        let names = (1...9).map { "hang-2026121\($0)T000000Z.txt" }
        let listing = names.shuffled() + ["hangs.log", "notes.txt"]
        #expect(PCodeHangWatchdog.staleSamples(in: listing, keep: 3) == Array(names.prefix(6)))
        #expect(PCodeHangWatchdog.staleSamples(in: listing, keep: 9).isEmpty)
        #expect(PCodeHangWatchdog.staleSamples(in: listing, keep: 20).isEmpty)
        #expect(PCodeHangWatchdog.staleSamples(in: listing, keep: 0) == names)
    }
}
