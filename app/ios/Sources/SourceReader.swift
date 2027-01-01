import SwiftUI
import UIKit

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

/// A file's text as it shows, and where its lines are. Made off the main thread, and not
/// changed after that.
final class ParsedSource: @unchecked Sendable {
    let text: NSAttributedString
    /// The same, for its parts: a text view makes a new one each time.
    let plain: NSString
    /// Where each line starts, in UTF-16 units.
    let starts: [Int]
    /// The width of the longest line.
    let width: CGFloat
    let font: UIFont

    /// Longer lines wrap anyway. The text is drawn as wide as they are, which takes memory.
    private static let widest = 300

    init(_ text: String, colors: [Int], size: CGFloat) {
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = 4 * advance
        let styled = NSMutableAttributedString(
            string: text, attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph])
        styled.beginEditing()
        for span in CodeColors.unpacked(colors, length: styled.length) {
            styled.addAttribute(.foregroundColor, value: span.kind.color, range: span.range)
        }
        styled.endEditing()
        var starts = [0], columns = 0, longest = 0, at = 0
        for unit in text.utf16 {
            at += 1
            switch unit {
            case 0x0A:
                starts.append(at)
                (longest, columns) = (max(longest, columns), 0)
            case 0x09: columns += 4 - columns % 4
            // Chinese, emoji and the like take two.
            default: columns += unit < 0x1100 ? 1 : 2
            }
        }
        self.text = styled
        plain = styled.string as NSString
        self.starts = starts
        width = ceil(advance * CGFloat(min(max(longest, columns), Self.widest) + 1))
    }

    var lineCount: Int { starts.count }

    /// The line that has the character at `location`, counted from 1.
    func line(at location: Int) -> Int {
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= location { low = middle + 1 } else { high = middle }
        }
        return max(1, low)
    }

    /// With the end of the last one.
    func range(of lines: ClosedRange<Int>) -> NSRange? {
        guard lines.lowerBound >= 1, lines.lowerBound <= starts.count else { return nil }
        let start = starts[lines.lowerBound - 1]
        let end = lines.upperBound < starts.count ? starts[lines.upperBound] : text.length
        return NSRange(location: start, length: end - start)
    }

    static func make(_ text: String, colors: [Int], size: CGFloat) async -> ParsedSource {
        await Task.detached(priority: .userInitiated) { ParsedSource(text, colors: colors, size: size) }.value
    }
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

/// UITextView only draws what is as wide as itself. So it gets as wide as the longest line, and
/// moves sideways in a view of its own, with the line numbers beside that.
final class SourceTextView: UIView, UITextViewDelegate {
    private static let inset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 12)

    let text: UITextView
    let layout = MarkingLayout()
    let sideways = UIScrollView()
    private let numbers = LineNumbers()
    private lazy var searched = SearchedSource(view: self)
    private lazy var finding = UIFindInteraction(sessionDelegate: searched)
    private let model: SourceReaderModel
    private(set) var source: ParsedSource?
    private var wraps = false
    /// By line, so that one stays itself while it is read.
    private var spoken: [Int: UIAccessibilityElement] = [:]
    /// Text to show once there is a size to lay it out in.
    private var incoming: NSAttributedString?
    /// Lines to go to once there is a size to center them in.
    private var target: ClosedRange<Int>?
    /// It is the line that was at the top, not one that was asked for.
    private var isPlaceKept = false

    init(model: SourceReaderModel) {
        self.model = model
        // The older layout says where each line is, for the numbers. It lays out everything, as its
        // guesses are far off for what it hasn't: 70 ms for 6,700 lines.
        let storage = NSTextStorage(), container = NSTextContainer()
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        text = UITextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        accessibilityIdentifier = "source"
        accessibilityContainerType = .list
        text.backgroundColor = .clear
        text.isEditable = false
        text.alwaysBounceVertical = true
        text.textContainerInset = Self.inset
        text.textContainer.lineFragmentPadding = 0
        text.contentInsetAdjustmentBehavior = .never
        text.delegate = self
        text.addInteraction(finding)
        sideways.contentInsetAdjustmentBehavior = .never
        sideways.isDirectionalLockEnabled = true
        sideways.delegate = self
        sideways.addSubview(text)
        numbers.view = self
        for view in [sideways, numbers] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // Find would otherwise leave matches behind the keyboard.
        keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            numbers.topAnchor.constraint(equalTo: topAnchor),
            numbers.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            numbers.bottomAnchor.constraint(equalTo: sideways.bottomAnchor),
            sideways.topAnchor.constraint(equalTo: topAnchor),
            sideways.leadingAnchor.constraint(equalTo: numbers.trailingAnchor),
            sideways.trailingAnchor.constraint(equalTo: trailingAnchor),
            sideways.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setWraps(_ wraps: Bool) {
        guard self.wraps != wraps else { return }
        let top = source == nil ? nil : topLine
        self.wraps = wraps
        sideways.contentOffset.x = 0
        layoutText()
        // Lines are as tall as they wrap, so the same place is somewhere else now.
        if let top { scroll(to: top, atTop: true) }
    }

    func show(_ source: ParsedSource, at lines: ClosedRange<Int>?) {
        guard self.source !== source else { return }
        self.source = source
        numbers.show(source)
        layout.marks = [:]
        let styled = NSMutableAttributedString(attributedString: source.text)
        if let lines, let range = source.range(of: lines) {
            styled.addAttribute(.backgroundColor, value: UIColor.systemBlue.withAlphaComponent(0.18), range: range)
            target = lines
        }
        incoming = styled
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutText()
        // Laid out at another width first, it would keep guessing by that.
        if let incoming, text.bounds.width > 0 {
            text.textStorage.setAttributedString(incoming)
            self.incoming = nil
            text.layoutIfNeeded()
        }
        guard let target, sideways.bounds.height > 0, window != nil else { return }
        self.target = nil
        // The first lines show, however many there are.
        let isLong = CGFloat(target.count) * (source?.font.lineHeight ?? 0) > text.bounds.height * 0.6
        scroll(to: target.lowerBound, atTop: isLong || isPlaceKept)
        isPlaceKept = false
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func layoutText() {
        let room = sideways.bounds.size
        guard room.width > 0, let source else { return }
        let width = wraps ? room.width : max(room.width, source.width + Self.inset.left + Self.inset.right)
        let frame = CGRect(x: 0, y: 0, width: width, height: room.height)
        if text.frame != frame {
            // Lines that wrap are in other places at another width.
            let top = wraps && incoming == nil && text.bounds.width > 0 && text.bounds.width != width ? topLine : nil
            text.frame = frame
            if let top, target == nil { (target, isPlaceKept) = (top...top, true) }
        }
        sideways.contentSize = CGSize(width: width, height: room.height)
        // Under the title, but not under the keyboard.
        let isCovered = sideways.frame.maxY < bounds.maxY - 1
        let insets = UIEdgeInsets(top: safeAreaInsets.top, left: 0, bottom: isCovered ? 0 : safeAreaInsets.bottom, right: 0)
        if text.contentInset != insets {
            let wasAtTop = text.contentOffset.y <= -text.contentInset.top
            text.contentInset = insets
            if wasAtTop { text.contentOffset.y = -insets.top }
        }
        placeIndicator()
        numbers.setNeedsDisplay()
    }

    /// Where it shows, not at the far end of the longest line.
    private func placeIndicator() {
        let right = text.bounds.width - sideways.bounds.width - sideways.contentOffset.x
        text.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: text.contentInset.top, left: 0, bottom: text.contentInset.bottom, right: max(0, right))
    }

    func scrollViewDidScroll(_ view: UIScrollView) {
        if view === text { numbers.setNeedsDisplay() } else { placeIndicator() }
    }

    // MARK: VoiceOver

    /// The lines that show, one by one. Asked of itself, a text view goes through all of a file.
    override var accessibilityElements: [Any]? {
        get {
            let old = spoken
            spoken = [:]
            return shownLines().map { line, place in
                let element = old[line] ?? UIAccessibilityElement(accessibilityContainer: self)
                let code = text(of: line...line)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                element.accessibilityLabel = "\(line), \(code.isEmpty ? "blank" : code)"
                element.accessibilityTraits = .staticText
                element.accessibilityFrameInContainerSpace = convert(place, from: text).intersection(bounds)
                spoken[line] = element
                return element
            }
        }
        set {}
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let inset = text.contentInset, page = text.bounds.height - inset.top - inset.bottom
        let lowest = max(-inset.top, text.contentSize.height + inset.bottom - text.bounds.height)
        let y: CGFloat
        switch direction {
        case .down, .previous: y = max(-inset.top, text.contentOffset.y - page)
        case .up, .next: y = min(lowest, text.contentOffset.y + page)
        default: return false
        }
        guard y != text.contentOffset.y else { return false }
        text.contentOffset.y = y
        UIAccessibility.post(notification: .pageScrolled, argument: shownLines().first.map { "Line \($0.line)" })
        return true
    }

    /// The lines in view, and where each is in the text view.
    func shownLines() -> [(line: Int, place: CGRect)] {
        guard let source, text.textStorage.length > 0, text.bounds.height > 0 else { return [] }
        let container = text.textContainer, length = text.textStorage.length
        let margin = text.textContainerInset
        let seen = CGRect(
            x: 0, y: text.contentOffset.y - margin.top, width: text.bounds.width, height: text.bounds.height)
        let characters = layout.characterRange(
            forGlyphRange: layout.glyphRange(forBoundingRect: seen, in: container), actualGlyphRange: nil)
        let first = source.line(at: characters.location)
        let last = source.line(at: max(characters.location, characters.upperBound - 1))
        // After a last line break there is a line, but no glyph.
        let hasEmptyEnd = last == source.lineCount - 1 && source.starts[last] == length
            && layout.extraLineFragmentRect.minY < seen.maxY
        return (first...(hasEmptyEnd ? last + 1 : last)).map { line in
            let start = source.starts[line - 1]
            guard start < length else { return (line, layout.extraLineFragmentRect.offsetBy(dx: 0, dy: margin.top)) }
            let end = line < source.lineCount ? source.starts[line] - 1 : length - 1
            let top = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: start), effectiveRange: nil)
            let bottom = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: max(start, end)), effectiveRange: nil)
            return (line, top.union(bottom).offsetBy(dx: 0, dy: margin.top))
        }
    }

    func find() { finding.presentFindNavigator(showingReplace: false) }

    func text(of lines: ClosedRange<Int>) -> String? {
        guard let source, let range = source.range(of: lines) else { return nil }
        return source.plain.substring(with: range)
    }

    /// Where the first line in view starts.
    fileprivate var firstInView: Int? { topLine.flatMap { source?.range(of: $0...$0)?.location } }

    var topLine: Int? {
        let y = text.contentOffset.y + text.contentInset.top + 12
        return text.closestPosition(to: CGPoint(x: Self.inset.left + 1, y: y)).flatMap {
            source?.line(at: text.offset(from: text.beginningOfDocument, to: $0))
        }
    }

    private func scroll(to line: Int, atTop: Bool) {
        guard let location = source?.range(of: line...line)?.location,
              let position = text.position(from: text.beginningOfDocument, offset: location) else { return }
        let inset = text.contentInset, margin = text.textContainerInset
        layout.ensureLayout(for: text.textContainer)
        let room = text.bounds.height - inset.top - inset.bottom
        let caret = text.caretRect(for: position)
        let wanted = atTop ? caret.minY - 12 : caret.midY - room / 2
        // `contentSize` can be nothing yet.
        let height = layout.usedRect(for: text.textContainer).height + margin.top + margin.bottom
        let goal = min(max(0, wanted), max(0, height - room)) - inset.top
        // The view's first layout puts it back at the top.
        for _ in 0..<2 where text.contentOffset.y != goal {
            text.contentOffset.y = goal
            text.layoutIfNeeded()
        }
    }

    /// Bring `range` into view, whichever way it is out of it.
    func show(_ range: NSRange, animated: Bool = !UIAccessibility.isReduceMotionEnabled) {
        guard let source, range.length > 0 else { return }
        let margin = text.textContainerInset
        let place = layout.boundingRect(
            forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: text.textContainer
        ).offsetBy(dx: margin.left, dy: margin.top)
        let top = text.contentOffset.y + text.contentInset.top
        let bottom = text.contentOffset.y + text.bounds.height - text.contentInset.bottom
        if place.minY < top || place.maxY > bottom { scroll(to: source.line(at: range.location), atTop: false) }
        let seen = sideways.contentOffset.x...(sideways.contentOffset.x + sideways.bounds.width - 16)
        guard !(seen.contains(place.minX) && seen.contains(place.maxX)) else { return }
        // With some of what is before it.
        let wantedX = place.maxX <= sideways.bounds.width - 16 ? 0 : place.minX - 48
        let last = max(0, sideways.contentSize.width - sideways.bounds.width)
        sideways.setContentOffset(CGPoint(x: min(max(0, wantedX), last), y: 0), animated: animated)
    }

    func textViewDidChangeSelection(_ view: UITextView) {
        let range = view.selectedRange
        guard range.length > 0, let source else {
            model.selection = nil
            return
        }
        // A selection to the end of a line can reach the start of the next.
        model.selection = .init(
            text: source.plain.substring(with: range),
            lines: source.line(at: range.location)...source.line(at: range.upperBound - 1))
    }
}

/// Marks parts of the text without changing it, which would lay it out again for each.
final class MarkingLayout: NSLayoutManager {
    var marks: [NSRange: UIColor] = [:]

    func mark(_ range: NSRange, _ color: UIColor?) {
        marks[range] = color
        invalidateDisplay(forCharacterRange: range)
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard !marks.isEmpty, let container = textContainers.first else { return }
        let shown = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        for (range, color) in marks where NSIntersectionRange(range, shown).length > 0 {
            color.setFill()
            enumerateEnclosingRects(
                forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
            ) { place, _ in
                UIBezierPath(roundedRect: place.offsetBy(dx: origin.x, dy: origin.y), cornerRadius: 3).fill()
            }
        }
    }
}

/// The numbers of the lines that show.
private final class LineNumbers: UIView {
    weak var view: SourceTextView?
    private var source: ParsedSource?
    private var font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private var width: CGFloat = 0

    init() {
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        contentMode = .redraw
        isUserInteractionEnabled = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: width, height: UIView.noIntrinsicMetric) }

    func show(_ source: ParsedSource) {
        self.source = source
        font = .monospacedSystemFont(ofSize: source.font.pointSize - 2, weight: .regular)
        let digits = max(2, String(source.lineCount).count)
        width = ceil((String(repeating: "0", count: digits) as NSString).size(withAttributes: [.font: font]).width) + 14
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let view, let source else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.secondaryLabel]
        // On one baseline with the code.
        let drop = source.font.ascender - font.ascender
        for (line, place) in view.shownLines() {
            let number = String(line) as NSString
            let x = bounds.width - 6 - number.size(withAttributes: attributes).width
            number.draw(at: CGPoint(x: x, y: place.minY - view.text.contentOffset.y + drop), withAttributes: attributes)
        }
    }
}

/// What Find searches, marks and goes to. A text view does that only for its own Find, which
/// can't move sideways to a match.
@MainActor
final class SearchedSource: NSObject, @MainActor UITextSearching, UIFindInteractionDelegate {
    typealias DocumentIdentifier = AnyHashable?

    /// Each is marked, and nobody goes through more.
    private static let mostMatches = 2_000
    private weak var view: SourceTextView?
    private var text: UITextView? { view?.text }

    init(view: SourceTextView) { self.view = view }

    func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
        UITextSearchingFindSession(searchableObject: self)
    }

    var supportsTextReplacement: Bool { false }
    /// Where it starts from: what is selected, or else the first line in view.
    var selectedTextRange: UITextRange? {
        guard let text, text.selectedRange.length == 0 else { return text?.selectedTextRange }
        guard let start = view?.firstInView, let place = text.position(from: text.beginningOfDocument, offset: start)
        else { return nil }
        return text.textRange(from: place, to: place)
    }

    func compare(_ found: UITextRange, toRange: UITextRange, document: AnyHashable??) -> ComparisonResult {
        text?.compare(found.start, to: toRange.start) ?? .orderedSame
    }

    func performTextSearch(
        queryString: String, options: UITextSearchOptions, resultAggregator: UITextSearchAggregator<AnyHashable?>
    ) {
        defer { resultAggregator.finishedSearching() }
        guard let text, !queryString.isEmpty else { return }
        for found in Self.matches(of: queryString, in: text.text, options: options) {
            guard let start = text.position(from: text.beginningOfDocument, offset: found.location),
                  let end = text.position(from: start, offset: found.length),
                  let range = text.textRange(from: start, to: end) else { return }
            resultAggregator.foundRange(range, searchString: queryString, document: nil)
        }
    }

    static func matches(of query: String, in text: String, options: UITextSearchOptions) -> [NSRange] {
        let text = text as NSString
        var found: [NSRange] = [], at = 0
        func isWord(_ place: Int) -> Bool {
            guard place >= 0, place < text.length, let scalar = Unicode.Scalar(text.character(at: place)) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        }
        while found.count < mostMatches {
            let next = text.range(
                of: query, options: options.stringCompareOptions, range: NSRange(location: at, length: text.length - at))
            guard next.length > 0 else { break }
            at = next.upperBound
            if options.wordMatchMethod != .contains, isWord(next.location - 1) { continue }
            if options.wordMatchMethod == .fullWord, isWord(next.upperBound) { continue }
            found.append(next)
        }
        return found
    }

    func decorate(foundTextRange: UITextRange, document: AnyHashable??, usingStyle style: UITextSearchFoundTextStyle) {
        let color: UIColor? = switch style {
        case .found: .systemYellow.withAlphaComponent(0.3)
        case .highlighted: .systemOrange.withAlphaComponent(0.65)
        default: nil
        }
        if let range = range(foundTextRange) { view?.layout.mark(range, color) }
    }

    func clearAllDecoratedFoundText() {
        guard let layout = view?.layout else { return }
        for range in layout.marks.keys { layout.mark(range, nil) }
    }

    func scrollRangeToVisible(_ range: UITextRange, inDocument document: AnyHashable??) {
        if let range = self.range(range) { view?.show(range) }
    }

    private func range(_ range: UITextRange) -> NSRange? {
        guard let text else { return nil }
        let start = text.offset(from: text.beginningOfDocument, to: range.start)
        return NSRange(location: start, length: text.offset(from: range.start, to: range.end))
    }
}
