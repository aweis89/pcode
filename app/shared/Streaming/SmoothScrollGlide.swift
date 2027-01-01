import CoreGraphics
import Foundation
import QuartzCore

/// Backlog-paced conveyor smooth-scroll glide for sticky-bottom streaming.
///
/// - `minSpeed = 180 pt/s` (~9 rows/s), `maxSpeed = 1400 pt/s` (~70 rows/s)
/// - `catchUpSeconds = 1.2s`: a bigger backlog moves faster, so it never falls far behind.
/// - While growth keeps arriving, the last stretch is spread out until the next one is due, so
///   streamed lines scroll as one steady motion instead of a dash and a stop each.
/// - With a `lagLimit`, growth comes into view within it: the glide speeds up as much as that
///   takes, past `maxSpeed` if need be, and jumps over what is overdue.
/// - It speeds up gently and brakes at a constant rate, coming to rest without a crawl.
struct SmoothScrollGlide: Equatable {
    var minSpeed: CGFloat
    var maxSpeed: CGFloat
    var catchUpSeconds: CGFloat
    var maxOffset: CGFloat

    /// Points remaining behind the target bottom origin (`> 0` while gliding downward).
    private(set) var remainingOffset: CGFloat = 0
    /// Current conveyor velocity in points/sec.
    private(set) var velocity: CGFloat = 0
    /// True while gently resuming after a return-to-pane dwell (uses `resumeSpeedMultiplier`
    /// and never clamps `remainingOffset` to `maxOffset`, so returning never jumps).
    private(set) var isResumeGlide: Bool = false
    /// Gentle speed multiplier used while catching up after returning to a paused pane.
    var resumeSpeedMultiplier: CGFloat = 0.8

    /// Braking rate into the bottom, in points/sec². Low for streamed text, which should come to
    /// rest softly; it caps the speed of a long glide, so a quick catch-up needs a higher one.
    var landingDeceleration: CGFloat
    /// Growth further apart than this has no rhythm worth pacing to.
    private static let longestArrivalGap: CGFloat = 1.0
    /// Smoothed time between growths. Kept when the glide lands, so a stream whose lines are
    /// each reached before the next still settles into its rhythm.
    private var arrivalGap: CGFloat?
    private var lastArrivalAt: TimeInterval?
    /// Glide time since the last growth.
    private var sinceArrival: CGFloat = 0

    /// How long a growth may stay below the fold, or nil for as long as the pace above takes.
    private let lagLimit: TimeInterval?
    /// Left for the soft landing, which is on screen but for its last line or two.
    private static let landingRoom: CGFloat = 40
    /// Where the bottom was after each growth still ahead, oldest first, on a scale where it is
    /// `bottom` now, and the glide time it happened at.
    private var growths: [Growth] = []
    private var bottom: CGFloat = 0
    private var elapsed: TimeInterval = 0

    private struct Growth: Equatable {
        var bottom: CGFloat
        let at: TimeInterval
    }

    var isActive: Bool {
        remainingOffset > 0.25
    }

    init(
        minSpeed: CGFloat = 180.0,
        maxSpeed: CGFloat = 1400.0,
        catchUpSeconds: CGFloat = 1.2,
        maxOffset: CGFloat = 2400.0,
        landingDeceleration: CGFloat = 700.0,
        lagLimit: TimeInterval? = nil
    ) {
        self.lagLimit = lagLimit
        self.minSpeed = max(20, minSpeed)
        self.maxSpeed = max(self.minSpeed, maxSpeed)
        self.catchUpSeconds = max(0.2, catchUpSeconds)
        self.maxOffset = max(64, maxOffset)
        self.landingDeceleration = max(100, landingDeceleration)
    }

    mutating func reset() {
        remainingOffset = 0
        velocity = 0
        isResumeGlide = false
        growths.removeAll(keepingCapacity: true)
        bottom = 0
    }

    /// Begin a gentle resume glide from zero velocity across `offset` points without clamping
    /// to `maxOffset`, so returning to a paused pane starts scrolling smoothly from where you left off.
    mutating func startResumeGlide(offset: CGFloat) {
        guard offset.isFinite, offset > 0.25 else {
            reset()
            return
        }
        reset()
        remainingOffset = offset
        isResumeGlide = true
    }

    /// Absorb a new bottom growth delta (`> 0` when content grew taller) into the active conveyor.
    mutating func addOffset(_ delta: CGFloat, at now: TimeInterval = CACurrentMediaTime()) {
        guard delta.isFinite, delta > 0.01 else { return }
        noteArrival(at: now)
        if isResumeGlide {
            remainingOffset += delta
        } else {
            remainingOffset = min(remainingOffset + delta, maxOffset)
            if lagLimit != nil {
                bottom += delta
                growths.append(Growth(bottom: bottom, at: elapsed))
            }
        }
    }

    private mutating func noteArrival(at now: TimeInterval) {
        if let last = lastArrivalAt {
            let gap = CGFloat(now - last)
            // Several rows measured in one pass are one arrival.
            guard gap > 0.03 else { return }
            arrivalGap = gap > Self.longestArrivalGap ? nil : arrivalGap.map { $0 * 0.7 + gap * 0.3 } ?? gap
        }
        lastArrivalAt = now
        sinceArrival = 0
    }

    /// Absorb a bottom shrink (e.g. an overestimated offscreen item measuring shorter) without
    /// pulling the viewport backward.
    mutating func absorbShrink(_ shrinkAmount: CGFloat) {
        guard shrinkAmount.isFinite, shrinkAmount > 0, remainingOffset > 0 else { return }
        remainingOffset = max(0, remainingOffset - shrinkAmount)
        bottom -= shrinkAmount
        for index in growths.indices { growths[index].bottom = min(growths[index].bottom, bottom) }
        if remainingOffset <= 0.25 {
            reset()
        }
    }

    /// Clamp `remainingOffset` downward when the user manually scrolls further toward the bottom
    /// during an active glide, so the next tick never snaps backward against their scroll.
    mutating func clampToRemaining(_ maxRemaining: CGFloat) {
        guard isActive, maxRemaining.isFinite else { return }
        let clamped = max(0, maxRemaining)
        if clamped <= 0.25 {
            reset()
        } else if clamped < remainingOffset {
            remainingOffset = clamped
        }
    }

    /// Advance the conveyor glide by `dt` seconds and return the new `remainingOffset`.
    @discardableResult
    mutating func step(dt: TimeInterval, speedMultiplier: CGFloat = 1.0) -> CGFloat {
        guard isActive else {
            reset()
            return 0
        }
        let clampedDt = CGFloat(min(max(dt, 1.0 / 240.0), 0.05))
        let resumeFactor: CGFloat = isResumeGlide ? max(0.2, resumeSpeedMultiplier) : 1.0
        let mult = max(0.15, speedMultiplier * resumeFactor)
        let effMin = minSpeed * mult
        let effMax = maxSpeed * mult
        let effCatchUp = max(0.15, catchUpSeconds / mult)

        sinceArrival += clampedDt
        elapsed += TimeInterval(clampedDt)
        let due = dueSpeed(dt: clampedDt, mult: mult)

        var floorSpeed = effMin
        if !isResumeGlide, let gap = arrivalGap {
            // Allow for a late arrival; once it is overdue, finish at the usual pace.
            let untilDue = gap * 1.25 - sinceArrival
            if untilDue > 0 { floorSpeed = min(effMin, remainingOffset / untilDue) }
        }
        let cruise = min(effMax, max(floorSpeed, remainingOffset / effCatchUp))
        let landing = sqrt(2 * landingDeceleration * mult * remainingOffset)
        let rawTarget = max(12, min(cruise, landing), due.speed)

        // Ease in, so new blocks never kick, but brake promptly enough to follow the landing.
        let blend = 1.0 - exp((rawTarget > velocity ? -8.0 : -24.0) * clampedDt)
        velocity = velocity + (rawTarget - velocity) * blend

        let advance = max(velocity * clampedDt, due.overdue)
        if advance >= remainingOffset - 0.25 {
            reset()
            return 0
        }
        remainingOffset -= advance
        return remainingOffset
    }

    /// The speed that brings every growth into view in time, and how far to go this frame for
    /// those already late.
    private mutating func dueSpeed(dt: CGFloat, mult: CGFloat) -> (speed: CGFloat, overdue: CGFloat) {
        guard let lagLimit else { return (0, 0) }
        let position = bottom - remainingOffset
        growths.removeAll { $0.bottom - position <= Self.landingRoom }
        var speed: CGFloat = 0
        var overdue: CGFloat = 0
        for growth in growths {
            let distance = growth.bottom - position - Self.landingRoom
            let left = CGFloat(lagLimit / TimeInterval(mult) - (elapsed - growth.at))
            if left <= dt { overdue = max(overdue, distance) }
            speed = max(speed, distance / max(left, dt))
        }
        return (speed, overdue)
    }
}
