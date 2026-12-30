import AppKit
import QuartzCore

/// The guides that join an expanded sub-agent, or the live heading, to the rows under it.
///
/// Nested rows are only shifted right, which leaves the eye to work out where a sub-agent's
/// calls end and the lead agent's resume. One hairline per nesting level drops from under
/// the parent's chevron (the start of the live heading's text), runs past its children, and
/// turns into the last one with a single rounded hook: a spine, not a file tree's elbow on
/// every row.
///
/// The document draws them (`TranscriptDocumentView.updateNestingGuides`) because a
/// guide spans rows and the gaps between them, and sits left of the rows it belongs to.
enum NestingGuides {
    /// One row of the stretch being drawn, in document coordinates.
    struct Row: Equatable {
        let id: String
        let depth: Int
        let minY: CGFloat
        let maxY: CGFloat
        /// An expanded card: it has an edge of its own for the hook to meet.
        let isCard: Bool
    }

    struct Guide: Equatable {
        /// The level and the parent row, which stay when the guide's rows change.
        let id: String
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
                out.append(Guide(id: "\(level)/\(rows[max(0, start - 1)].id)", x: x, top: top, hookY: hookY, hookMaxX: hookMaxX))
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

/// Draws the guides, one line each, and moves them along with the rows they join.
final class NestingGuideLayer: CALayer {
    /// The lines on screen at some moment, for a later one to move from.
    struct Drawn {
        fileprivate struct Line {
            let x: CGFloat
            let top: CGFloat
            let path: CGPath
            let color: CGColor?
        }

        fileprivate let lines: [String: Line]
    }

    private(set) var guides: [NestingGuides.Guide] = []
    /// By `Guide.id`.
    private(set) var lines: [String: CAShapeLayer] = [:]

    override init() {
        super.init()
        // Under the rows: a guide passes beside them and meets an expanded card's edge.
        zPosition = -1
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ guides: [NestingGuides.Guide], color: CGColor, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        self.guides = guides
        let ids = Set(guides.map(\.id))
        for (id, line) in lines where !ids.contains(id) {
            line.removeFromSuperlayer()
            lines[id] = nil
        }
        for guide in guides {
            let line = lines[guide.id] ?? addLine(id: guide.id)
            line.strokeColor = color
            line.contentsScale = scale
            let path = NestingGuides.path(for: [guide])
            guard line.path != path else { continue }
            line.path = path
            // It heads for where the line was to end.
            line.removeAnimation(forKey: Self.glideKey)
        }
    }

    private func addLine(id: String) -> CAShapeLayer {
        let line = Self.makeLine()
        addSublayer(line)
        lines[id] = line
        return line
    }

    private static func makeLine() -> CAShapeLayer {
        let line = CAShapeLayer()
        line.fillColor = nil
        line.lineWidth = NestingGuides.lineWidth
        line.lineCap = .round
        line.lineJoin = .round
        return line
    }

    var drawn: Drawn {
        var drawn: [String: Drawn.Line] = [:]
        for guide in guides {
            guard let line = lines[guide.id], let path = line.path else { continue }
            // Partway through a glide the screen lags the model. Before its first frame there
            // is nothing on screen to go by.
            let gliding = line.animation(forKey: Self.glideKey) == nil ? nil : line.presentation()?.path
            drawn[guide.id] = .init(
                x: guide.x, top: guide.top, path: gliding.flatMap { $0.isEmpty ? nil : $0 } ?? path,
                color: line.strokeColor)
        }
        return Drawn(lines: drawn)
    }

    /// Move from the lines `start`, in step with the rows' own glide (`glideRow`) when they
    /// slide from `shift` points away. With none, the rows stay put on screen and each line only
    /// grows or shrinks from its parent. New lines fade in, and lines with no rows left fade out.
    ///
    /// The live heading's row is replaced by a group when its first call folds. The guide hangs
    /// from the same spot, so it is the same line to the reader and goes on from where it was.
    func glide(from start: Drawn, shift: CGFloat?, limit: CGFloat, _ motion: Motion.Glide) {
        var gone = start.lines.filter { lines[$0.key] == nil }
        let (duration, timing) = (motion.duration, motion.timing)
        for guide in guides {
            guard let line = lines[guide.id] else { continue }
            let before = start.lines[guide.id] ?? {
                let same = gone.first {
                    abs($0.value.x - guide.x) < 0.5 && abs($0.value.top + (shift ?? 0) - guide.top) < 1
                }
                return same.flatMap { gone.removeValue(forKey: $0.key) }
            }()
            guard let before else {
                line.animate("opacity", from: 0, to: 1, duration: duration, timing: timing, key: "pcode.guide.fade")
                continue
            }
            let shift = shift ?? guide.top - before.top
            var offset = CGAffineTransform(translationX: 0, y: shift)
            guard abs(before.top + shift - guide.top) < limit,
                  let from = before.path.copy(using: &offset), from != line.path
            else { continue }
            line.animate("path", from: from, to: line.path, duration: duration, timing: timing, key: Self.glideKey)
        }
        // Rows that jump leave no spot on screen for their old line to fade in.
        guard let shift, abs(shift) < limit else { return }
        for line in gone.values { fadeOut(line, shift: shift, motion) }
    }

    /// Draw a line that is no longer in `lines` once more, going.
    private func fadeOut(_ line: Drawn.Line, shift: CGFloat, _ motion: Motion.Glide) {
        var offset = CGAffineTransform(translationX: 0, y: shift)
        let ghost = Self.makeLine()
        ghost.strokeColor = line.color
        ghost.contentsScale = contentsScale
        ghost.path = line.path.copy(using: &offset)
        ghost.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { ghost.removeFromSuperlayer() }
        addSublayer(ghost)
        ghost.animate(
            "opacity", from: 1, to: 0, duration: motion.fadeDuration, timing: Motion.easeOut, key: "pcode.guide.fade")
        CATransaction.commit()
    }

    static let glideKey = "pcode.guide.glide"
}

private extension CAShapeLayer {
    func animate(
        _ keyPath: String, from: Any?, to: Any?, duration: CFTimeInterval, timing: CAMediaTimingFunction, key: String
    ) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = timing
        add(animation, forKey: key)
    }
}

extension TranscriptDocumentView {
    /// Where the work after the live heading starts. It is shown a level deeper, nested in the
    /// heading as it will be once it folds, so opening the heading doesn't move the calls running
    /// below. Only the layout knows; a row's own `depth` still says what it belongs to.
    var liveWorkStart: Int { firstLiveWorkID.flatMap(indexOfItem(id:)) ?? .max }

    private func shownDepth(at index: Int, liveFrom start: Int) -> Int {
        items[index].depth + (index >= start ? 1 : 0)
    }

    /// How far a nested run is followed past the mounted rows to find where it starts and
    /// ends. A longer run still draws; its guide just begins or stops at this bound.
    static let nestingGuideScanLimit = 2000

    /// The stretch of rows whose guides can show in `range`: `range` widened to take in
    /// the whole of any nested run it touches, and that run's parent.
    func nestingGuideStretch(around range: Range<Int>) -> Range<Int>? {
        let live = liveWorkStart
        guard !range.isEmpty, range.upperBound <= items.count,
              range.contains(where: { shownDepth(at: $0, liveFrom: live) > 0 })
        else { return nil }
        var lower = range.lowerBound
        let lowerBound = max(0, lower - Self.nestingGuideScanLimit)
        while lower > lowerBound, shownDepth(at: lower, liveFrom: live) > 0 { lower -= 1 }
        var upper = range.upperBound
        let upperBound = min(items.count, upper + Self.nestingGuideScanLimit)
        while upper < upperBound, shownDepth(at: upper - 1, liveFrom: live) > 0,
              shownDepth(at: upper, liveFrom: live) > 0 { upper += 1 }
        return lower..<upper
    }

    /// The guides for the rows in and around `range` (see `NestingGuides.guides`).
    func nestingGuides(around range: Range<Int>, column: Column) -> [NestingGuides.Guide] {
        // With no room for the hang the glyphs are off the column the spines follow.
        guard column.originX >= ToolRowHeader.hang,
              let stretch = nestingGuideStretch(around: range)
        else { return [] }
        let header = ToolRowHeader.self
        let live = liveWorkStart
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
                // The heading moves from its own row to the work's first group in place.
                id: item.id == liveHeadingID ? LiveHeading.rowID : item.id,
                depth: shownDepth(at: index, liveFrom: live),
                minY: entry.yOffset, maxY: entry.yOffset + entry.height, isCard: isCard)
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
