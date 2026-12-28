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
    /// One for each side, or empty when none is described: then the labels sit on the pictures.
    private(set) var captions: [CGRect] = []
    /// One for the slider, the slideshow (with its filmstrip) and clips, which share a frame;
    /// otherwise one for each picture.
    private(set) var panes: [CGRect] = []
    var size: CGSize {
        let all = captions + panes
        return CGSize(width: all.map(\.maxX).max() ?? 0, height: all.map(\.maxY).max() ?? 0)
    }

    /// Between a header and its picture.
    private static let captionGap: CGFloat = 6
    /// A header next to another takes at least this much, however narrow the pictures are.
    private static let leastCaptionWidth: CGFloat = 296

    init(_ spec: ComparisonSpec, sizes: [CGSize?], width: CGFloat, layout: ComparisonLayout) {
        let gap = ComparisonView.gap, count = CGFloat(spec.sides.count), gaps = gap * (count - 1)
        // The width every header has together, side by side.
        let least = spec.isDescribed ? min(width, Self.leastCaptionWidth * count + gaps) : 0
        func columns(_ across: CGFloat) -> [CGRect] {
            let column = (across - gaps) / count
            return spec.sides.indices.map { CGRect(x: CGFloat($0) * (column + gap), y: 0, width: column, height: 0) }
        }
        let layout = spec.resolved(layout)
        let whole = spec.hasClips
            ? ClipComparisonView.fitted(sizes, width: width) : ComparisonView.fitted(sizes, width: width, layout: layout)
        let alone = spec.isDescribed ? max(whole.width, min(Self.leastCaptionWidth * 2 + gap, width)) : whole.width
        switch layout {
        case _ where spec.hasClips, .slider:
            let top = placeCaptions(spec, in: columns(max(whole.width, least)))
            panes = [CGRect(origin: CGPoint(x: 0, y: top), size: whole)]
        case .slideshow:
            // All in one place, since one shows at a time, with room for the longest.
            let top = placeCaptions(spec, in: spec.sides.map { _ in CGRect(x: 0, y: 0, width: alone, height: 0) })
            panes = [CGRect(origin: CGPoint(x: 0, y: top), size: whole)]
        case .sideBySide:
            let pane = CGSize(width: (whole.width - gaps) / count, height: whole.height)
            let places = columns(max(whole.width, least))
            let top = placeCaptions(spec, in: places)
            panes = places.map { CGRect(origin: CGPoint(x: $0.minX, y: top), size: pane) }
        case .stacked:
            let pane = CGSize(width: whole.width, height: (whole.height - gaps) / count)
            var y: CGFloat = 0
            for side in spec.sides {
                if spec.isDescribed {
                    let height = ComparisonCaption.height(side, width: alone)
                    captions.append(CGRect(x: 0, y: y, width: alone, height: height))
                    y += height + Self.captionGap
                }
                panes.append(CGRect(origin: CGPoint(x: 0, y: y), size: pane))
                y += pane.height + (spec.isDescribed ? gap * 1.5 : gap)
            }
        }
    }

    /// Put the headers in `columns`, if there are any. Returns where the pictures start.
    private mutating func placeCaptions(_ spec: ComparisonSpec, in columns: [CGRect]) -> CGFloat {
        guard spec.isDescribed else { return 0 }
        // On the same line above the pictures, however long each is.
        captions = zip(spec.sides, columns).map { side, column in
            CGRect(x: column.minX, y: 0, width: column.width, height: ComparisonCaption.height(side, width: column.width))
        }
        return (captions.map(\.height).max() ?? 0) + Self.captionGap
    }
}
