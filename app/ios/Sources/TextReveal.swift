import UIKit

/// Reveal the new ink, not new substrings: UIKit lays out the whole update once,
/// and display ticks only change a layer mask. Never replay history on mount.
@MainActor
final class TextReveal {
    private weak var view: UITextView?
    private var link: CADisplayLink?
    private var queue = RevealQueue()
    private let mask = CALayer()
    private let above = CALayer()
    private let edge = CAGradientLayer()
    private var lines: [CGRect] = []
    private var measuredWidth: CGFloat = 0
    private var start = 0
    private var previousTime: CFTimeInterval = 0

    init() {
        above.backgroundColor = UIColor.black.cgColor
        edge.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        mask.addSublayer(above)
        mask.addSublayer(edge)
    }

    func append(to view: UITextView, from offset: Int) {
        if link == nil {
            // Cover the incoming text before assigning it, or a frame of the entire
            // update flashes on screen before the display link's first tick.
            let caret = view.caretRect(for: view.endOfDocument)
            guard view.window != nil, !caret.isNull, caret.height > 0,
                  view.baseWritingDirection(for: view.endOfDocument, in: .backward) != .rightToLeft else { return }
            self.view = view
            draw(in: view, line: caret, x: caret.minX)
            start = offset
            previousTime = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            self.link = link
            link.add(to: .main, forMode: .common)
        }
        // Wait for SwiftUI to assign this update's final bounds before measuring.
        lines = []
    }

    func stop() {
        link?.invalidate()
        link = nil
        view?.layer.mask = nil
        view = nil
        lines = []
        queue.reset()
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let view, view.window != nil, !UIAccessibility.isReduceMotionEnabled,
              view.selectedRange.length == 0 else { return stop() }
        if lines.isEmpty {
            guard let first = view.position(from: view.beginningOfDocument, offset: start),
                  let range = view.textRange(from: first, to: view.endOfDocument) else { return stop() }
            measuredWidth = view.bounds.width
            let rects = view.selectionRects(for: range)
            // Let UIKit handle bidirectional runs without a left-to-right mask.
            guard !rects.contains(where: { $0.writingDirection == .rightToLeft }) else { return stop() }
            // UIKit can report the two selection handles before the interior lines.
            lines = rects.map(\.rect).filter { !$0.isEmpty }.sorted {
                $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY
            }
            let extent = lines.reduce(CGFloat.zero) { $0 + $1.width }
            guard extent > 0 else { return stop() }
            if queue.isEmpty {
                queue.enqueue(itemID: "text", style: .inkSweep, targetExtent: extent, featherMargin: 0, isOpen: true)
            } else {
                queue.updateExtent(for: "text", targetExtent: extent)
            }
        }
        guard measuredWidth == view.bounds.width else { return stop() }
        let dt = link.targetTimestamp - previousTime
        previousTime = link.targetTimestamp
        _ = queue.step(dt: dt, isVisible: { _ in true })
        guard let entry = queue.entries.first, !entry.isWaitingForText else { return stop() }
        var remaining = entry.progress
        for rect in lines {
            if remaining < rect.width {
                draw(in: view, line: rect, x: rect.minX + remaining)
                return
            }
            remaining -= rect.width
        }
        stop()
    }

    private func draw(in view: UITextView, line: CGRect, x: CGFloat) {
        let feather: CGFloat = 16
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = view.bounds
        above.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: line.minY)
        edge.frame = CGRect(x: 0, y: line.minY, width: x + feather, height: line.height)
        edge.locations = [0, NSNumber(value: Double(x / (x + feather))), 1]
        if view.layer.mask !== mask { view.layer.mask = mask }
        CATransaction.commit()
    }
}
