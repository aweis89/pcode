import AppKit

/// The header over one side of a comparison: its label, then what the writer says it shows.
/// Clicks go to whatever is under it.
final class ComparisonCaption: NSView {
    private let text: NSAttributedString

    init(_ side: ComparisonSpec.Side, foreground: NSColor, secondary: NSColor, alignment: NSTextAlignment = .left) {
        text = Self.text(side, foreground: foreground, secondary: secondary, alignment: alignment)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(side.spoken)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsDisplay = true }
        super.setFrameSize(newSize)
    }

    override func draw(_ dirtyRect: NSRect) { text.draw(with: bounds, options: [.usesLineFragmentOrigin]) }

    /// Room for a side's whole text: a description cut short would not say what it is for.
    static func height(_ side: ComparisonSpec.Side, width: CGFloat) -> CGFloat {
        let room = CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        return ceil(text(side, foreground: .labelColor, secondary: .labelColor, alignment: .left)
            .boundingRect(with: room, options: [.usesLineFragmentOrigin]).height)
    }

    private static func text(
        _ side: ComparisonSpec.Side, foreground: NSColor, secondary: NSColor, alignment: NSTextAlignment
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.paragraphSpacing = 2
        let made = NSMutableAttributedString(string: side.label, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: secondary,
            .paragraphStyle: paragraph,
        ])
        if let description = side.description {
            made.append(NSAttributedString(string: "\n\(description)", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: foreground,
                .paragraphStyle: paragraph,
            ]))
        }
        return made
    }
}

extension ComparisonSpec.Side {
    var spoken: String { [label, description].compactMap { $0 }.joined(separator: ": ") }
}

/// Where a comparison's headers and pictures go in the width its row has.
struct ComparisonPlan: Equatable {
    /// Empty when neither side is described: then the labels sit on the pictures instead.
    private(set) var captions: [CGRect] = []
    /// One for the slider and for clips, which share a frame; otherwise one for each picture.
    private(set) var panes: [CGRect] = []
    var size: CGSize {
        let all = captions + panes
        return CGSize(width: all.map(\.maxX).max() ?? 0, height: all.map(\.maxY).max() ?? 0)
    }

    /// Between a header and its picture.
    private static let captionGap: CGFloat = 6
    /// Two headers side by side take at least this much, however narrow the pictures are.
    private static let leastCaptionWidth: CGFloat = 600

    init(_ spec: ComparisonSpec, sizes: [CGSize?], width: CGFloat, layout: ComparisonLayout) {
        let gap = ComparisonView.gap
        if spec.hasClips {
            share(ClipComparisonView.fitted(sizes, width: width), spec, width: width)
            return
        }
        let whole = ComparisonView.fitted(sizes, width: width, layout: layout)
        switch layout {
        case .slider:
            share(whole, spec, width: width)
        case .sideBySide:
            let pane = CGSize(width: (whole.width - gap) / 2, height: whole.height)
            let least = spec.isDescribed ? min(Self.leastCaptionWidth, width) : 0
            let column = max(pane.width, (least - gap) / 2)
            let columns = [0, column + gap].map { CGRect(x: $0, y: 0, width: column, height: 0) }
            let top = placeCaptions(spec, in: columns)
            panes = columns.map { CGRect(origin: CGPoint(x: $0.minX, y: top), size: pane) }
        case .stacked:
            let pane = CGSize(width: whole.width, height: (whole.height - gap) / 2)
            guard spec.isDescribed else {
                panes = [0, pane.height + gap].map { CGRect(origin: CGPoint(x: 0, y: $0), size: pane) }
                return
            }
            let captionWidth = max(pane.width, min(Self.leastCaptionWidth, width))
            var y: CGFloat = 0
            for side in [spec.before, spec.after] {
                let height = ComparisonCaption.height(side, width: captionWidth)
                captions.append(CGRect(x: 0, y: y, width: captionWidth, height: height))
                y += height + Self.captionGap
                panes.append(CGRect(origin: CGPoint(x: 0, y: y), size: pane))
                y += pane.height + gap * 1.5
            }
        }
    }

    /// Both sides in one frame, each with its header over its half.
    private mutating func share(_ frame: CGSize, _ spec: ComparisonSpec, width: CGFloat) {
        let gap = ComparisonView.gap
        let across = max(frame.width, min(Self.leastCaptionWidth, width)), column = (across - gap) / 2
        let top = placeCaptions(spec, in: [0, column + gap].map { CGRect(x: $0, y: 0, width: column, height: 0) })
        panes = [CGRect(origin: CGPoint(x: 0, y: top), size: frame)]
    }

    /// Put the headers in `columns`, if there are any. Returns where the pictures start.
    private mutating func placeCaptions(_ spec: ComparisonSpec, in columns: [CGRect]) -> CGFloat {
        guard spec.isDescribed else { return 0 }
        let heights = zip([spec.before, spec.after], columns).map { ComparisonCaption.height($0, width: $1.width) }
        // On the same line above the pictures, however long each is.
        captions = zip(columns, heights).map { CGRect(x: $0.minX, y: 0, width: $0.width, height: $1) }
        return (heights.max() ?? 0) + Self.captionGap
    }
}
