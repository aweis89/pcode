import AppKit
import QuartzCore

/// The guides that join an expanded sub-agent, or the live heading, to the rows under it.
///
/// Nested rows are only shifted right, which leaves the eye to work out where a sub-agent's
/// calls end and the lead agent's resume. One hairline per nesting level drops from under
/// the parent's chevron (or the start of an open live heading's text), runs past its children, and turns into the last one with a
/// single rounded hook: a spine, not a file tree's elbow on every row.
///
/// The document draws them (`TranscriptDocumentView.updateNestingGuides`) because a
/// guide spans rows and the gaps between them, and sits left of the rows it belongs to.
enum NestingGuides {
    /// One row of the stretch being drawn, in document coordinates.
    struct Row: Equatable {
        let depth: Int
        let minY: CGFloat
        let maxY: CGFloat
        /// An expanded card: it has an edge of its own for the hook to meet.
        let isCard: Bool
    }

    struct Guide: Equatable {
        /// The spine's x.
        let x: CGFloat
        let top: CGFloat
        /// Where the hook turns into the last child (its glyph's centre line).
        let hookY: CGFloat
        /// Where the hook ends, right of `x`.
        let hookMaxX: CGFloat
    }

    /// Horizontal run of the hook past the spine, short of a collapsed row's glyph.
    static let hookLength: CGFloat = 7
    static let hookRadius: CGFloat = 4
    static let lineWidth: CGFloat = 1

    /// The guides for `rows`, a contiguous stretch of the transcript.
    ///
    /// Each run of rows at `depth >= d` gets one guide at level `d`, from the bottom of the
    /// row before it (its parent) to its last row at exactly `depth == d`. `spineX(d)` is
    /// the x of the chevron a level-`d` row's parent shows; `glyphMidY` is how far
    /// below a row's top its own glyph centres; `cardInset` is how far right of its spine
    /// a nested card's left edge sits.
    static func guides(
        rows: [Row],
        glyphMidY: CGFloat,
        cardInset: CGFloat,
        spineX: (Int) -> CGFloat
    ) -> [Guide] {
        var out: [Guide] = []
        let maxDepth = rows.map(\.depth).max() ?? 0
        guard maxDepth > 0 else { return out }
        for level in 1...maxDepth {
            var index = 0
            while index < rows.count {
                guard rows[index].depth >= level else {
                    index += 1
                    continue
                }
                let start = index
                var lastDirect: Int?
                while index < rows.count, rows[index].depth >= level {
                    if rows[index].depth == level { lastDirect = index }
                    index += 1
                }
                guard let last = lastDirect else { continue }
                // A spine hangs from the row one level out. Rows that arrive deeper than
                // that (their own parent not shown) have no glyph above to hang from.
                if start > 0, rows[start - 1].depth != level - 1 { continue }
                let x = spineX(level)
                let child = rows[last]
                // A run with no parent in the stretch starts at its own first row.
                let top = start > 0 ? rows[start - 1].maxY : rows[start].minY
                let hookY = min(child.minY + glyphMidY, child.maxY)
                guard hookY > top + hookRadius else { continue }
                let hookMaxX = x + (child.isCard ? max(0, min(cardInset, hookLength)) : hookLength)
                out.append(Guide(x: x, top: top, hookY: hookY, hookMaxX: hookMaxX))
            }
        }
        return out
    }

    /// `guides` as one stroked path. Lines sit on half points so a hairline fills whole
    /// pixels at any backing scale.
    static func path(for guides: [Guide]) -> CGPath {
        let path = CGMutablePath()
        for guide in guides {
            let x = floor(guide.x) + 0.5
            let y = floor(guide.hookY) + 0.5
            let endX = max(x, guide.hookMaxX)
            let radius = min(hookRadius, endX - x, y - guide.top)
            path.move(to: CGPoint(x: x, y: guide.top))
            path.addLine(to: CGPoint(x: x, y: y - radius))
            if radius > 0 {
                path.addQuadCurve(to: CGPoint(x: x + radius, y: y), control: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: endX, y: y))
        }
        return path
    }
}

/// Draws the guides, and moves them along with the rows they join.
final class NestingGuideLayer: CAShapeLayer {
    /// What is on screen at some moment, for a later one to move from.
    struct Drawn {
        fileprivate let path: CGPath
        fileprivate let spines: [CGFloat]
    }

    private(set) var guides: [NestingGuides.Guide] = []

    override init() {
        super.init()
        fillColor = nil
        lineWidth = NestingGuides.lineWidth
        lineCap = .round
        lineJoin = .round
        opacity = 0
        // Under the rows: a guide passes beside them and meets an expanded card's edge.
        zPosition = -1
        actions = ["path": NSNull(), "opacity": NSNull(), "strokeColor": NSNull(), "contentsScale": NSNull()]
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ guides: [NestingGuides.Guide], color: CGColor, scale: CGFloat) {
        self.guides = guides
        opacity = guides.isEmpty ? 0 : 1
        strokeColor = color
        contentsScale = scale
        path = NestingGuides.path(for: guides)
    }

    /// Nil when nothing is drawn.
    var drawn: Drawn? {
        guard !guides.isEmpty, let path else { return nil }
        // Partway through a glide the screen lags the model. Before its first frame there is
        // nothing on screen to go by.
        let gliding = animation(forKey: Self.glideKey) == nil ? nil : presentation()?.path
        return Drawn(path: gliding.flatMap { $0.isEmpty ? nil : $0 } ?? path, spines: guides.map(\.x))
    }

    /// Move from what was drawn, `shift` points away, to what is now, in step with the rows'
    /// own glide (`glideRow`). The first guide fades in; ones that join other rows than before
    /// just change.
    func glide(from start: Drawn?, shift: CGFloat, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        guard !guides.isEmpty else { return removeAllAnimations() }
        guard let start else {
            return animate("opacity", from: 0, to: 1, duration: duration, timing: timing, key: Self.fadeKey)
        }
        guard start.spines == guides.map(\.x) else { return removeAnimation(forKey: Self.glideKey) }
        var offset = CGAffineTransform(translationX: 0, y: shift)
        guard let from = start.path.copy(using: &offset), from != path else { return }
        animate("path", from: from, to: path, duration: duration, timing: timing, key: Self.glideKey)
    }

    private func animate(
        _ keyPath: String, from: Any?, to: Any?, duration: CFTimeInterval, timing: CAMediaTimingFunction, key: String
    ) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = timing
        add(animation, forKey: key)
    }

    private static let glideKey = "pcode.guides.glide"
    private static let fadeKey = "pcode.guides.fade"
}

extension TranscriptDocumentView {
    /// How deep the row at `index` is shown. The work after the live heading counts as nested
    /// in it, as it will be once it folds, so opening the heading doesn't move the calls running
    /// below. Only the layout knows; the row's own `depth` still says what it belongs to.
    func shownDepth(at index: Int) -> Int { items[index].depth + (isLiveWork(at: index) ? 1 : 0) }

    /// Whether the row at `index` is work after the live heading.
    func isLiveWork(at index: Int) -> Bool {
        firstLiveWorkID.flatMap(indexOfItem(id:)).map { index >= $0 } ?? false
    }

    /// How far a nested run is followed past the mounted rows to find where it starts and
    /// ends. A longer run still draws; its guide just begins or stops at this bound.
    static let nestingGuideScanLimit = 2000

    /// The stretch of rows whose guides can show in `range`: `range` widened to take in
    /// the whole of any nested run it touches, and that run's parent.
    func nestingGuideStretch(around range: Range<Int>) -> Range<Int>? {
        guard !range.isEmpty, range.upperBound <= items.count,
              range.contains(where: { shownDepth(at: $0) > 0 })
        else { return nil }
        var lower = range.lowerBound
        let lowerBound = max(0, lower - Self.nestingGuideScanLimit)
        while lower > lowerBound, shownDepth(at: lower) > 0 { lower -= 1 }
        var upper = range.upperBound
        let upperBound = min(items.count, upper + Self.nestingGuideScanLimit)
        while upper < upperBound, shownDepth(at: upper - 1) > 0, shownDepth(at: upper) > 0 { upper += 1 }
        return lower..<upper
    }

    /// The guides for the rows in and around `range` (see `NestingGuides.guides`).
    func nestingGuides(around range: Range<Int>, column: Column) -> [NestingGuides.Guide] {
        // With no room for the hang the glyphs are off the column the spines follow.
        guard column.originX >= ToolRowHeader.hang,
              let stretch = nestingGuideStretch(around: range)
        else { return [] }
        let header = ToolRowHeader.self
        let rows = stretch.map { index -> NestingGuides.Row in
            let item = items[index]
            let entry = layoutEngine.entries[index]
            let isCard: Bool
            switch item.payload {
            case .tool(_, let isExpanded), .diff(_, let isExpanded): isCard = isExpanded
            case .toolGroup: isCard = false
            default: isCard = false
            }
            return NestingGuides.Row(
                depth: shownDepth(at: index), minY: entry.yOffset, maxY: entry.yOffset + entry.height, isCard: isCard)
        }
        // A nested row's view starts one `depthIndent` right of its parent's, and the spine
        // sits under the parent's glyph, so every nested card's edge is this far from it.
        let glyphMidX = header.chevronMidX
        return NestingGuides.guides(
            rows: rows,
            glyphMidY: header.glyphFrame(headerHeight: header.height, typography: typography).midY,
            cardInset: TranscriptItem.depthIndent - glyphMidX,
            spineX: { level in
                column.originX - header.hang + CGFloat(level - 1) * TranscriptItem.depthIndent + glyphMidX
            })
    }
}
