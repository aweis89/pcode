import AppKit
import Combine
import QuartzCore

/// The caret while dictating: it takes the text view's own caret's place, breathes, and
/// swells with the voice, so it is plain where the words are going. With Reduce Motion it
/// is a still, thicker caret.
@MainActor
final class PCodeDictationCaret {
    let color: NSColor
    let view: PCodeDictationCaretView
    private weak var textView: NSTextView?
    private var levels: AnyCancellable?
    private var resized: AnyCancellable?

    init(textView: NSTextView, meter: PCodeDictationMeter?) {
        self.textView = textView
        let composer = textView as? PCodeComposerTextView
        color = composer?.caretColor ?? textView.insertionPointColor ?? .controlAccentColor
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        view = PCodeDictationCaretView(color: color, still: still)
        if let composer { composer.hidesCaret = true } else { textView.insertionPointColor = .clear }
        textView.addSubview(view)
        if !still {
            levels = meter?.$levels.sink { [weak view] in view?.show(level: CGFloat($0.last ?? 0)) }
        }
        // A new width wraps the text differently.
        resized = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: textView)
            .sink { [weak self] _ in self?.update() }
        update()
    }

    /// Move to where the text view's caret is now.
    func update() {
        guard let textView else { return }
        let caret = Self.rect(in: textView)
        view.frame = NSRect(
            x: caret.minX - PCodeDictationCaretView.reach, y: caret.minY,
            width: PCodeDictationCaretView.reach * 2, height: caret.height)
    }

    func remove() {
        levels = nil
        resized = nil
        view.removeFromSuperview()
        if let composer = textView as? PCodeComposerTextView {
            composer.hidesCaret = false
        } else {
            textView?.insertionPointColor = color
        }
    }

    /// The end of the selection. An empty view may have no line to measure yet, so its caret
    /// is worked out from the font.
    private static func rect(in textView: NSTextView) -> NSRect {
        let end = NSRange(location: NSMaxRange(textView.selectedRange()), length: 0)
        if let window = textView.window {
            let screen = textView.firstRect(forCharacterRange: end, actualRange: nil)
            if screen.height > 0 { return textView.convert(window.convertFromScreen(screen), from: nil) }
        }
        let font = textView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let origin = textView.textContainerOrigin
        return NSRect(
            x: origin.x + (textView.textContainer?.lineFragmentPadding ?? 0), y: origin.y,
            width: 0, height: ceil(font.ascender - font.descender + font.leading))
    }
}

/// A rounded bar with a soft glow, centered on the insertion point.
final class PCodeDictationCaretView: NSView {
    /// Room on each side of the insertion point for the widest bar.
    static let reach: CGFloat = 3
    private static let restingWidth: CGFloat = 2.5
    private let bar = CALayer()

    init(color: NSColor, still: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        bar.backgroundColor = color.cgColor
        bar.shadowColor = color.cgColor
        bar.shadowOffset = .zero
        bar.shadowOpacity = 0.8
        bar.shadowRadius = 2
        layer?.addSublayer(bar)
        setAccessibilityElement(false)
        guard !still else { return }
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 1
        breathe.toValue = 0.45
        breathe.duration = 0.7
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // Survives the window being hidden and shown again.
        breathe.isRemovedOnCompletion = false
        bar.add(breathe, forKey: "breathe")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Clicks belong to the text.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private(set) var level: CGFloat = 0

    /// `level` is 0 for silence, 1 for a raised voice.
    func show(level: CGFloat) {
        guard level != self.level else { return }
        self.level = level
        place(animated: true)
    }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    private func place(animated: Bool) {
        let width = Self.restingWidth + (Self.reach * 2 - Self.restingWidth) * min(1, max(0, level)) * 0.8
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.08)
        bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        bar.position = CGPoint(x: bounds.midX, y: bounds.midY)
        bar.cornerRadius = width / 2
        bar.shadowRadius = 2 + level * 5
        CATransaction.commit()
    }
}
