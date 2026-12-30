import AppKit
import QuartzCore

extension CALayer {
    static let rowArrivalKey = "pcode.row.arrival"
    static let rowShiftKey = "pcode.row.shift"

    /// Bring in a one-line row that just started. With Reduce Motion it only fades.
    func playRowArrival(reduceMotion: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.scaled(Motion.rowArrivalFadeDuration)
        fade.timingFunction = Motion.easeOut
        let arrival = CAAnimationGroup()
        arrival.animations = [fade]
        if !reduceMotion {
            // The row's contents rise, not the row, which may be gliding to its place meanwhile.
            let rise = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
            rise.fromValue = Motion.rowArrivalRise
            rise.toValue = 0
            rise.duration = Motion.scaled(Motion.rowArrivalDuration)
            rise.timingFunction = Motion.easeOutCubic
            arrival.animations?.append(rise)
        }
        arrival.duration = Motion.scaled(Motion.rowArrivalDuration)
        // Set, so that a view taking the row over (`replaceItem`) can go on from here.
        arrival.beginTime = convertTime(CACurrentMediaTime(), from: nil)
        add(arrival, forKey: Self.rowArrivalKey)
    }

    /// Slide a transcript row, or the heading over one, to its new place from `shift` points
    /// away. Shifts of `limit` or more jump.
    func glideRow(from shift: CGFloat, limit: CGFloat, _ motion: Motion.Glide) {
        guard abs(shift) > 1, abs(shift) < limit else {
            // A row that now stays put must not keep sliding toward a stale target.
            return removeAnimation(forKey: Self.rowShiftKey)
        }
        let glide = CABasicAnimation(keyPath: "transform.translation.y")
        glide.fromValue = shift
        glide.toValue = 0
        glide.duration = motion.duration
        glide.timingFunction = motion.timing
        // Set, so that a row arriving below can join in part way (`followGlide`).
        glide.beginTime = convertTime(CACurrentMediaTime(), from: nil)
        add(glide, forKey: Self.rowShiftKey)
    }

    /// A row that just came in under one still sliding into place keeps its distance from it.
    func followGlide(of above: CALayer) {
        guard let glide = above.animation(forKey: Self.rowShiftKey) else { return }
        add(glide, forKey: Self.rowShiftKey)
    }

    /// Slide a row that stepped in or out as the live heading over it came or went.
    func stepRow(from shift: CGFloat, _ motion: Motion.Glide) {
        guard abs(shift) == TranscriptItem.depthIndent else { return }
        let step = CABasicAnimation(keyPath: "transform.translation.x")
        step.fromValue = shift
        step.toValue = 0
        step.duration = motion.duration
        step.timingFunction = motion.timing
        add(step, forKey: "pcode.row.step")
    }
}

extension TranscriptDocumentView {
    func animateExpandedGroupChildren(_ childIDs: [String]) {
        let timing = Motion.easeOutCubic
        for (idx, childID) in childIDs.prefix(12).enumerated() {
            guard let view = mountedViews[childID], let viewLayer = view.layer else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0

            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = -6.0
            slide.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [fade, slide]
            group.duration = Motion.scaled(Motion.chevronDuration)
            group.beginTime = CACurrentMediaTime() + Double(idx) * Motion.scaled(0.012)
            group.timingFunction = timing
            group.fillMode = .backwards
            viewLayer.add(group, forKey: "pcode.group.childReveal")
        }
    }

    func captureRowBitmapLayer(for view: NSView) -> (layer: CALayer, drawnFrame: CGRect)? {
        guard view.bounds.width > 1,
              view.bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let cgImage = rep.cgImage else { return nil }
        let rowLayer = CALayer()
        rowLayer.contents = cgImage
        rowLayer.contentsScale = window?.backingScaleFactor ?? 2.0
        rowLayer.anchorPoint = CGPoint(x: 0, y: 0)
        // Start from where the row is drawn, including any shift still sliding it into place.
        let drawnFrame = view.frame.offsetBy(dx: 0, dy: Self.inFlightShift(of: view))
        rowLayer.bounds = CGRect(origin: .zero, size: drawnFrame.size)
        rowLayer.cornerRadius = view.layer?.cornerRadius ?? 5
        if let masked = view.layer?.maskedCorners {
            rowLayer.maskedCorners = masked
        }
        rowLayer.masksToBounds = true
        return (rowLayer, drawnFrame)
    }

    /// The `transform.translation.y` a row is currently drawn at by an in-flight shift animation.
    static func inFlightShift(of view: NSView) -> CGFloat {
        guard let value = view.layer?.presentation()?.value(forKeyPath: "transform.translation.y") as? NSNumber
        else { return 0 }
        return CGFloat(value.doubleValue)
    }

    /// A call can start while the rows above it are still closing a gap. It joins their slide,
    /// or the one above would be drawn over it until it was over.
    func followGlides(newRows: Set<String>) {
        for id in newRows {
            guard let index = itemIndexByID[id], index > 0, let row = mountedViews[id]?.layer,
                  let above = mountedViews[items[index - 1].id]?.layer
            else { continue }
            row.followGlide(of: above)
        }
    }
}
