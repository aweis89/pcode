import AppKit
import QuartzCore
import Testing
@testable import Pcode

@MainActor
struct ProviderLogoMotionTests {
    private static let frame = 1.0 / 30

    private func run(_ motion: inout ProviderLogoMotion, seconds: Double, rate: Double?) {
        for _ in 0..<Int(seconds / Self.frame) { motion.step(Self.frame, targetRate: rate) }
    }

    @Test func easesIntoItsTempo() {
        var motion = ProviderLogoMotion()
        motion.step(Self.frame, targetRate: 1)
        #expect(motion.rate > 0 && motion.rate < 0.1)
        run(&motion, seconds: 4, rate: 1)
        #expect(abs(motion.rate - 1) < 0.01)
        #expect(abs(motion.amount - 1) < 0.01)
    }

    @Test(arguments: [0.1, 0.7, 1.3, 2.9, 5.2])
    func finishesItsCycleWithoutTurningBack(_ seconds: Double) {
        var motion = ProviderLogoMotion()
        run(&motion, seconds: seconds, rate: 1.4)
        var previous = motion.cycle
        var frames = 0
        while !motion.isAtRest, frames < 300 {
            motion.step(Self.frame, targetRate: nil)
            frames += 1
            guard !motion.isAtRest else { break }
            #expect(motion.cycle >= previous - 1e-9)
            previous = motion.cycle
        }
        #expect(motion.isAtRest)
        #expect(abs(previous - previous.rounded()) < 0.01)
    }

    @Test func workThatResumesWhileSettlingCarriesOn() {
        var motion = ProviderLogoMotion()
        run(&motion, seconds: 2, rate: 1)
        run(&motion, seconds: 0.2, rate: nil)
        let (cycle, rate) = (motion.cycle, motion.rate)
        motion.step(Self.frame, targetRate: 1)
        #expect(motion.cycle > cycle)
        #expect(abs(motion.rate - rate) < 0.1)
    }

    @Test(arguments: ProviderLogo.allCases)
    func everyGestureRestsAsTheLogo(_ logo: ProviderLogo) {
        let gesture = ProviderLogoGesture(logo)
        let rest = gesture.transform(cycle: 0, amount: 0, size: 13)
        for (x, y) in [(6.0, 0.0), (0.0, 6.0)] {
            let moved = CGPoint(x: x, y: y).applying(CATransform3DGetAffineTransform(rest))
            #expect(abs(moved.x - x) < 1e-6 && abs(moved.y - y) < 1e-6)
        }
        // Six clicks or one cycle: back where it started, with no jump at the seam.
        let cycles = gesture == .ratchet ? 6.0 : 1.0
        let end = gesture.transform(cycle: cycles, amount: 0, size: 13)
        #expect(abs(end.m11 - 1) < 1e-6 && abs(end.m22 - 1) < 1e-6 && abs(end.m12) < 1e-6)
    }

    @Test func theTumblingLogoNeverBlinksOut() {
        for step in 0..<200 {
            let pose = ProviderLogoGesture.tumble.transform(cycle: Double(step) / 200, amount: 1, size: 13)
            let area = pose.m11 * pose.m22 - pose.m12 * pose.m21
            #expect(abs(area) > 0.15)
        }
    }

    @Test func antigravitySpinsAFullTurn() {
        let gesture = ProviderLogoGesture(.antigravity)
        #expect(gesture == .spin)
        let half = gesture.transform(cycle: 0.5, amount: 1, size: 13)
        #expect(half.m11 < -0.99 && half.m22 < -0.99)
    }

    @Test func holdsStillWhileIdleOrWaitingOnTheUser() {
        for inView in [false, true] {
            #expect(LiveProviderLogo.activity(phase: "Thinking", isRunning: false, headingInView: inView) == nil)
            #expect(LiveProviderLogo.activity(phase: "Waiting for approval", isRunning: true, headingInView: inView) == nil)
            #expect(LiveProviderLogo.activity(phase: "Session host failed", isRunning: true, headingInView: inView) == nil)
        }
    }

    @Test func picksUpWithThePhaseOnlyWhileTheHeadingIsOutOfView() {
        #expect(LiveProviderLogo.activity(phase: "Thinking", isRunning: true, headingInView: false) == .thinking)
        #expect(LiveProviderLogo.activity(phase: "Running tests", isRunning: true, headingInView: false) == .executing)
        #expect(LiveProviderLogo.activity(phase: "Running tests", isRunning: true, headingInView: true) == .waiting)
        #expect(ActivityState.allCases.allSatisfy { ProviderLogoMotion.pace($0) >= ProviderLogoMotion.pace(.waiting) })
    }

    /// Amber needs no motion: a wait on the user, or Reduce Motion, holds the logo still.
    @Test func attentionShowsOnALogoAtRest() {
        let view = LiveProviderLogoNSView(frame: NSRect(x: 0, y: 0, width: 13, height: 13))
        view.update(logo: .google, isDark: true, activity: nil, needsAttention: true, onScreen: true)
        #expect(view.showsAttention && !view.isTicking)
        view.update(logo: .google, isDark: true, activity: nil, onScreen: true)
        #expect(!view.showsAttention)
    }

    @Test func ticksOnlyWhileThereIsMotionToShow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.titled], backing: .buffered, defer: false)
        let monitor = WindowActivityMonitor.forWindow(window)
        monitor.setStateForTesting(.active)
        defer { monitor.setStateForTesting(nil) }
        let view = LiveProviderLogoNSView(frame: NSRect(x: 0, y: 0, width: 13, height: 13))
        window.contentView?.addSubview(view)

        view.update(logo: .claude, isDark: true, activity: nil, onScreen: true)
        #expect(!view.isTicking)
        view.update(logo: .claude, isDark: true, activity: .thinking, onScreen: true)
        #expect(view.isTicking)
        monitor.setStateForTesting(.hidden)
        #expect(!view.isTicking)
        monitor.setStateForTesting(.active)
        #expect(view.isTicking)

        for frame in 0..<30 { view.tick(Double(frame) * Self.frame) }
        #expect(!view.motion.isAtRest)
        view.update(logo: .claude, isDark: true, activity: nil, onScreen: true)
        #expect(view.isTicking)
        for frame in 30..<330 where view.isTicking { view.tick(Double(frame) * Self.frame) }
        #expect(view.motion.isAtRest)
        #expect(!view.isTicking)
        view.teardown()
    }
}
