import SwiftUI

/// Keeps a page at its end while text comes in, in one steady motion, with the Mac's pace.
///
/// It moves the scroll view itself. Through `ScrollPosition`, each line would start an animation
/// of its own, and each frame would update the whole conversation's view.
@MainActor
final class PageGlide {
    weak var page: UIScrollView?
    /// Where in the content to stop, once that is at the top of what shows, and what to do there.
    var stop: (y: CGFloat, action: () -> Void)?
    /// Another animation has the page.
    var isSuspended = false

    private var glide = SmoothScrollGlide(lagLimit: RevealQueue.scrollLagLimit)
    private var link: CADisplayLink?
    private var previousTime: CFTimeInterval = 0
    /// SwiftUI says that the text grew before the scroll view knows, so being at the end isn't
    /// being done.
    private static let patience: TimeInterval = 0.25
    /// For how long it has been at the end.
    private var rested: TimeInterval = 0
    /// The offset it set last, before rounding it to a pixel.
    private var offset: CGFloat?

    var isActive: Bool { link != nil }

    /// Go on to the end, however far that moves. Stops by itself once there.
    func follow() {
        rested = 0
        guard link == nil, !isSuspended, page != nil else { return }
        previousTime = CACurrentMediaTime()
        let link = CADisplayLink(target: DisplayTarget { [weak self] in self?.tick($0) }, selector: #selector(DisplayTarget.tick))
        link.preferredFrameRateRange = .smooth
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func cancel() {
        link?.invalidate()
        link = nil
        stop = nil
        offset = nil
        glide.reset()
    }

    private func tick(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - previousTime
        previousTime = link.targetTimestamp
        if !step(by: dt) { cancel() }
    }

    /// Whether there is further to go.
    private func step(by dt: TimeInterval) -> Bool {
        guard let page, page.window != nil, !isSuspended,
              !page.isTracking, !page.isDragging, !page.isDecelerating else { return false }
        let inset = page.adjustedContentInset
        let end = max(-inset.top, page.contentSize.height + inset.bottom - page.bounds.height)
        let now = page.contentOffset.y
        var from = offset ?? now
        if abs(now - from) > 1 {
            // A tap on the status bar: let it.
            if now < from, end - now > page.bounds.height / 8 { return false }
            from = now
        }
        let change = end - from - glide.remainingOffset
        if change > 0.25 { glide.addOffset(change) } else if change < -0.25 { glide.absorbShrink(-change) }
        var to = end - glide.step(dt: dt)
        var hasArrived = false
        if let stop, to >= stop.y - inset.top {
            to = stop.y - inset.top
            hasArrived = true
        }
        offset = to
        let scale = page.traitCollection.displayScale
        let rounded = (to * scale).rounded() / scale
        if rounded != now { page.contentOffset.y = rounded }
        if hasArrived {
            let action = stop?.action
            stop = nil
            action?()
            return false
        }
        rested = glide.isActive ? 0 : rested + dt
        return rested < Self.patience
    }
}

/// Finds the scroll view SwiftUI made around it.
struct PageFinder: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    private final class Finder: UIView {
        var found: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let page { found?(page) }
        }
    }

    func makeUIView(context: Context) -> UIView {
        let view = Finder()
        view.found = found
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

extension UIView {
    /// The page it is on. A text view scrolls too, and so does wide code, but only sideways.
    var page: UIScrollView? {
        var view = superview
        while let now = view {
            if let scroll = now as? UIScrollView, !(now is UITextView), !scroll.isSideways { return scroll }
            view = now.superview
        }
        return nil
    }
}

private extension UIScrollView {
    var isSideways: Bool { contentSize.width > bounds.width + 1 && contentSize.height <= bounds.height + 1 }
}

extension CAFrameRateRange {
    /// As fast as the screen goes. An iPhone needs `CADisableMinimumFrameDurationOnPhone`, too.
    static let smooth = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
}

/// A display link keeps its target for as long as it runs. This lets the owner go.
@MainActor
final class DisplayTarget: NSObject {
    private let action: (CADisplayLink) -> Void

    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }

    @objc func tick(_ link: CADisplayLink) { action(link) }
}
