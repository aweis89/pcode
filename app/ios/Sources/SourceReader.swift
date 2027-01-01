import Runestone
import SwiftUI

/// Tells the toolbar around a `SourceReader` what is selected in it, and passes on its taps.
@MainActor @Observable
final class SourceReaderModel {
    /// Lines picked by hand, and the text in them that is.
    struct Selection: Equatable {
        let text: String
        let lines: ClosedRange<Int>
    }

    fileprivate(set) var selection: Selection?
    @ObservationIgnored fileprivate weak var view: SourceTextView?

    func find() { view?.find() }
    func text(of lines: ClosedRange<Int>) -> String? { view?.text(of: lines) }
}

/// A source file to read: colored, with line numbers, and open at the lines that were meant.
struct SourceReader: UIViewRepresentable {
    let source: ParsedSource
    let lines: ClosedRange<Int>?
    let wraps: Bool
    let model: SourceReaderModel

    func makeUIView(context: Context) -> SourceTextView {
        let view = SourceTextView(model: model)
        model.view = view
        return view
    }

    func updateUIView(_ view: SourceTextView, context: Context) {
        view.setWraps(wraps)
        view.show(source, at: lines)
    }
}

final class SourceTextView: UIView, @MainActor TextViewDelegate {
    private let text = TextView()
    private let model: SourceReaderModel
    private var shown: TextViewState?
    /// Lines to go to once there is a size to center them in.
    private var target: ClosedRange<Int>?

    init(model: SourceReaderModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        text.backgroundColor = .systemBackground
        text.isEditable = false
        text.showLineNumbers = true
        text.isFindInteractionEnabled = true
        text.alwaysBounceVertical = true
        text.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 12)
        text.gutterLeadingPadding = 8
        text.gutterTrailingPadding = 6
        text.selectionBarColor = .tintColor
        text.selectionHighlightColor = .tintColor.withAlphaComponent(0.25)
        text.accessibilityIdentifier = "source"
        text.editorDelegate = self
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        // Find would otherwise leave matches behind the keyboard.
        keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: topAnchor),
            text.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: trailingAnchor),
            text.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _: UITraitCollection) in
            view.text.redisplayVisibleLines()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setWraps(_ wraps: Bool) {
        guard text.isLineWrappingEnabled != wraps else { return }
        let top = shown == nil ? nil : topLine
        text.isLineWrappingEnabled = wraps
        text.contentOffset.x = -text.adjustedContentInset.left
        // Lines are as tall as they wrap, so the same place is somewhere else now.
        if let top { scroll(to: top, atTop: true) }
    }

    func show(_ source: ParsedSource, at lines: ClosedRange<Int>?) {
        guard shown !== source.state else { return }
        shown = source.state
        text.setState(source.state)
        if let lines, let range = range(of: lines) {
            text.highlightedRanges = [
                HighlightedRange(range: range, color: UIColor.systemBlue.withAlphaComponent(0.18))
            ]
            target = lines
        }
        // Colors come a moment after the text, which would flash.
        text.alpha = 0
        setNeedsLayout()
        UIView.animate(withDuration: 0.12, delay: 0.06) { self.text.alpha = 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let target, text.bounds.height > 0, window != nil else { return }
        self.target = nil
        // The first lines show, however many there are.
        let isLong = CGFloat(target.count) * (text.theme.font.lineHeight) > text.bounds.height * 0.6
        scroll(to: target.lowerBound, atTop: isLong)
    }

    func find() { text.findInteraction?.presentFindNavigator(showingReplace: false) }

    func text(of lines: ClosedRange<Int>) -> String? { range(of: lines).flatMap(text.text(in:)) }

    private func location(of line: Int) -> Int? { text.location(at: TextLocation(lineNumber: line - 1, column: 0)) }

    private func range(of lines: ClosedRange<Int>) -> NSRange? {
        guard let start = location(of: lines.lowerBound) else { return nil }
        let end = location(of: lines.upperBound + 1) ?? (text.text as NSString).length
        return NSRange(location: start, length: max(0, end - start))
    }

    private var topLine: Int? {
        let top = CGPoint(x: text.gutterWidth + 1, y: text.contentOffset.y + text.adjustedContentInset.top + 12)
        return text.closestPosition(to: top).flatMap {
            text.textLocation(at: text.offset(from: text.beginningOfDocument, to: $0))
        }.map { $0.lineNumber + 1 }
    }

    /// `goToLine` and `scrollRangeToVisible` lay out every line above first, which takes a third
    /// of a second for line 5,000, and stop with the line at the bottom edge.
    private func scroll(to line: Int, atTop: Bool) {
        guard let location = location(of: line) else { return }
        // Lines are as tall as they wrap, which is only known once they are laid out.
        for _ in 0..<8 {
            let before = text.contentOffset.y
            guard let position = text.position(from: text.beginningOfDocument, offset: location) else { return }
            let caret = text.caretRect(for: position)
            let inset = text.adjustedContentInset
            let room = text.bounds.height - inset.top - inset.bottom
            let wanted = atTop ? caret.minY - 12 : caret.midY - room / 2
            let last = max(0, text.contentSize.height - room)
            text.contentOffset.y = min(max(0, wanted), last) - inset.top
            text.layoutIfNeeded()
            // Its lines are in a view inside it, which that doesn't always reach.
            for view in text.subviews {
                view.setNeedsLayout()
                view.layoutIfNeeded()
            }
            if abs(text.contentOffset.y - before) < 1 { break }
        }
    }

    func textViewDidChangeSelection(_ textView: TextView) {
        let range = textView.selectedRange
        guard range.length > 0, let picked = textView.text(in: range),
              let first = textView.textLocation(at: range.location)?.lineNumber,
              // A selection to the end of a line can reach the start of the next.
              let last = textView.textLocation(at: range.upperBound - 1)?.lineNumber else {
            model.selection = nil
            return
        }
        model.selection = .init(text: picked, lines: first + 1...max(first, last) + 1)
    }
}
