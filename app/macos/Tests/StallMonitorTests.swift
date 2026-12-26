import Foundation
import os
import Testing
@testable import Pcode

@Suite(.serialized)
struct StallMonitorTests {
    @Test func meterReportsOnlyLongWork() {
        var meter = StallMeter()
        #expect(meter.mark(busy: true, now: 0, cpu: 0) == nil)
        #expect(meter.mark(busy: true, now: 0.2, cpu: 0.2) == nil)
        // Each step starts its own stretch: two short ones aren't a stall.
        #expect(meter.mark(busy: true, now: 0.4, cpu: 0.4) == nil)
        #expect(meter.mark(busy: false, now: 0.75, cpu: 0.5)
            == StallMeter.Stall(duration: 0.75 - 0.4, cpu: 0.5 - 0.4))
        // Asleep for a minute is not a stall.
        #expect(meter.mark(busy: true, now: 60, cpu: 0.5) == nil)
    }

    @Test func condensedKeepsTheTopAndTheAppsOwnFrames() {
        let frames = (0..<8).map { StallMonitor.Symbol(text: "f\($0)", isApp: $0 == 5) }
        #expect(StallMonitor.condensed(frames, innermost: 2) == ["f0", "f1", "…", "f5"])
        #expect(StallMonitor.condensed(frames, innermost: 8, limit: 3) == ["f0", "f1", "f2", "…"])
    }

    /// Blocks the real main thread and reads back which function did it.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func catchesAShortStallWithItsStack() {
        let reports = OSAllocatedUnfairLock(initialState: [String]())
        let monitor = StallMonitor { _, text in reports.withLock { $0.append(text()) } }
        monitor.start()
        defer { monitor.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        // Only this stall is under test, not whatever else the test host was doing.
        reports.withLock { $0 = [] }

        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { stallTheMainThread() }
        RunLoop.main.run(until: Date().addingTimeInterval(1))

        let ours = reports.withLock { $0 }.filter { $0.contains("stallTheMainThread") }
        #expect(ours.count == 1)
        #expect(ours.first?.hasPrefix("stall ") == true)
    }
}

@inline(never)
private func stallTheMainThread() {
    Thread.sleep(forTimeInterval: 0.6)
}
