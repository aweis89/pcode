import AppKit
import QuartzCore

/// A running row's mark: a dot that slowly breathes. The live heading above has the spinner
/// (`LiveHeadingView`), and a second one per call beside it would compete.
final class RunningDotView: NSView {
    private static let animationKey = "pcode.dot.breath"
    static let diameter: CGFloat = 5
    /// The dot's centre, on the chevron's axis, from the glyph box's left edge.
    static let midX: CGFloat = ToolRowHeader.chevronMidX - ToolRowHeader.glyphX
    private let dot = CALayer()
    private var color: NSColor = .pcodeAccent
    private var animationController: RepeatingAnimationController?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dot.cornerRadius = Self.diameter / 2
        layer?.addSublayer(dot)
        animationController = RepeatingAnimationController(
            layer: dot,
            key: Self.animationKey,
            activeFrameRate: CAFrameRateRange(minimum: 8, maximum: 20, preferred: 15),
            inactiveFrameRate: nil,
            makeAnimation: { _ in
                let breath = CABasicAnimation(keyPath: "opacity")
                breath.fromValue = 1.0
                breath.toValue = 0.4
                breath.duration = 1.2
                breath.autoreverses = true
                breath.repeatCount = .infinity
                breath.isRemovedOnCompletion = false
                breath.timingFunction = Motion.easeInOut
                // Every dot on the page breathes together.
                breath.beginTime = 0
                breath.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: 2.4)
                return breath
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let controller = animationController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animationController?.attach(to: window)
    }

    override func layout() {
        super.layout()
        placeDot()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    func startAnimating(color: NSColor) {
        self.color = color
        applyColor()
        placeDot()
        animationController?.setRequested(true)
    }

    func stopAnimating() {
        animationController?.setRequested(false)
    }

    private func placeDot() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = Self.diameter
        dot.frame = CGRect(x: Self.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        CATransaction.commit()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = color.cgColor
            CATransaction.commit()
        }
    }
}
