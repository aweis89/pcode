import AppKit
import QuartzCore

/// When each prompt that just arrived did, so a row mounted for it part way through (the
/// host's echo replacing the stand-in, say) goes on from there instead of starting over or
/// snapping into place.
struct PromptArrivals {
    private var startedAt: [String: CFTimeInterval] = [:]
    /// The arrival of a stand-in just taken away for the echo that is about to replace it.
    private var handedOver: CFTimeInterval?

    mutating func begin(_ rowID: String, at now: CFTimeInterval) {
        startedAt = startedAt.filter { Self.isMoving($0.value, at: now) }
        startedAt[rowID] = now
    }

    /// The stand-in `rowID` is about to be replaced by the prompt the host echoed.
    mutating func handOver(_ rowID: String) { handedOver = startedAt.removeValue(forKey: rowID) }

    /// The next prompt after `handOver` is that echo.
    mutating func takeOver(_ rowID: String) {
        guard let start = handedOver else { return }
        handedOver = nil
        startedAt[rowID] = start
    }

    /// When `rowID` arrived, while it is still moving into place.
    func start(of rowID: String, at now: CFTimeInterval) -> CFTimeInterval? {
        startedAt[rowID].flatMap { Self.isMoving($0, at: now) ? $0 : nil }
    }

    private static func isMoving(_ start: CFTimeInterval, at now: CFTimeInterval) -> Bool {
        now - start < Motion.scaled(Motion.promptArrivalDuration)
    }
}

extension CALayer {
    static let promptArrivalKey = "pcode.prompt.arrival"

    /// Bring a sent prompt in whole: it rises a little out of the composer's direction, growing
    /// from `anchor` (this layer's coordinates) as it fades in. Compositor-only, so no row's
    /// layout changes. With Reduce Motion it only fades.
    func playPromptArrival(startedAt start: CFTimeInterval, anchor: CGPoint, scale: CGFloat, reduceMotion: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.scaled(Motion.promptArrivalFadeDuration)
        fade.timingFunction = Motion.easeOut

        let arrival = CAAnimationGroup()
        arrival.animations = [fade]
        if !reduceMotion {
            let rise = CABasicAnimation(keyPath: "transform")
            rise.fromValue = Self.promptArrivalTransform(anchor: anchor, scale: scale)
            rise.toValue = CATransform3DIdentity
            rise.duration = Motion.scaled(Motion.promptArrivalDuration)
            rise.timingFunction = Motion.easeOutCubic
            arrival.animations?.append(rise)
        }
        arrival.duration = Motion.scaled(Motion.promptArrivalDuration)
        arrival.beginTime = convertTime(start, from: nil)
        add(arrival, forKey: Self.promptArrivalKey)
    }

    /// Scaled about `anchor`, and lowered by the rise. A row's layer turns about its own origin.
    static func promptArrivalTransform(anchor: CGPoint, scale: CGFloat) -> CATransform3D {
        CATransform3D(
            m11: scale, m12: 0, m13: 0, m14: 0,
            m21: 0, m22: scale, m23: 0, m24: 0,
            m31: 0, m32: 0, m33: 1, m34: 0,
            m41: anchor.x * (1 - scale), m42: anchor.y * (1 - scale) + Motion.promptArrivalRise, m43: 0, m44: 1)
    }
}
