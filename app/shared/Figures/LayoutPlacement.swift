import CoreText
import Foundation

/// Sizes and places a diagram's boxes, with room between them for the arrows that pass.
struct LayoutPlacement {
    typealias Node = LayoutTags.Node

    /// What fits a transcript at full size, less the margin for lines around the outside.
    static let roomyWidth: CGFloat = 640
    /// Wider than this and its words are too small once it is shrunk to fit.
    static let maxWidth: CGFloat = 1100, maxHeight: CGFloat = 2400
    static let padding: CGFloat = 14, titleHeight: CGFloat = 20
    static let nameSize: CGFloat = 13, smallSize: CGFloat = 12
    /// How far an arrow back to its own box goes out.
    static let loopReach: CGFloat = 16
    static let nameLine: CGFloat = 17, smallLine: CGFloat = 16

    /// Frames that stand apart, each an option or a case of its own.
    let options: [Node]

    /// `room` is extra space where labelled arrows pass. Nil if it can't be made narrow enough
    /// to read.
    init?(_ tags: LayoutTags, room: CGFloat = 0) {
        let root = tags.root
        for arrow in tags.arrows where arrow.from === arrow.to {
            let lines = Self.labelLines(arrow.label), widest = lines.map { Self.width($0, size: Self.smallSize) }.max()
            arrow.from.loopHeight = max(arrow.from.loopHeight, 58, CGFloat(lines.count) * 15 + 20)
            arrow.from.loopRoom = max(arrow.from.loopRoom, Self.loopReach + (widest.map { $0 + 10 } ?? 4))
        }
        for wrap in [190, 150, 120, 96] as [CGFloat] {
            Self.measure(root, wrap: wrap, arrows: Self.crossings(tags.arrows), room: room)
            if root.frame.width <= Self.roomyWidth { break }
        }
        guard root.frame.width <= Self.maxWidth, root.frame.height <= Self.maxHeight else { return nil }
        Self.place(root, in: root.frame)

        let tops = root.children.flatMap { [.row, .column].contains($0.kind) ? $0.children : [$0] }.filter { $0.kind == .group }
        func top(_ node: Node) -> Int? { tops.firstIndex { $0.contains(node) } }
        options = tops.count > 1 && tags.arrows.allSatisfy { top($0.from) == top($0.to) } ? tops : []
    }

    // MARK: Words

    // Made once: it takes longer than measuring with one. A finished font never changes.
    nonisolated(unsafe) private static let nameFont = font(.system, nameSize), smallFont = font(.system, smallSize)
    nonisolated(unsafe) private static let boldFont = font(.emphasizedSystem, nameSize)

    private static func font(_ kind: CTFontUIFontType, _ size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(kind, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    static func width(_ text: String, size: CGFloat, isBold: Bool = false) -> CGFloat {
        let font = isBold ? boldFont : size == smallSize ? smallFont : nameFont
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(
            nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary))
        return CTLineGetTypographicBounds(line, nil, nil, nil).rounded(.up)
    }

    /// Never splits a word. The last line isn't left with one short word if it can be helped.
    static func lines(_ text: String, size: CGFloat, isBold: Bool = false, within limit: CGFloat) -> [String] {
        guard !text.isEmpty else { return [] }
        let whole = width(text, size: size, isBold: isBold)
        guard whole > limit else { return [text] }
        let even = min(limit, whole / (whole / limit).rounded(.up) * 1.15)
        var lines: [String] = []
        for word in text.split(separator: " ") {
            if let last = lines.last, width("\(last) \(word)", size: size, isBold: isBold) <= even {
                lines[lines.count - 1] = "\(last) \(word)"
            } else {
                lines.append(String(word))
            }
        }
        return lines
    }

    // MARK: Room for arrows

    private struct Crossing {
        var count = 0
        /// Labels of arrows that go no further, which need their room right here.
        var labels = 0, lines = 0, widest: CGFloat = 0
    }
    private struct Place: Hashable { let parent: ObjectIdentifier, index: Int }

    /// The arrows that pass between two neighbours.
    private static func crossings(_ arrows: [LayoutTags.Arrow]) -> [Place: Crossing] {
        var crossings: [Place: Crossing] = [:]
        for arrow in arrows where arrow.from !== arrow.to {
            var parent = arrow.from.parent
            while let known = parent, !known.contains(arrow.to) { parent = known.parent }
            guard let parent, let from = parent.children.firstIndex(where: { $0.contains(arrow.from) }),
                  let to = parent.children.firstIndex(where: { $0.contains(arrow.to) }) else { continue }
            let label = labelLines(arrow.label)
            for index in min(from, to)..<max(from, to) {
                var crossing = crossings[Place(parent: ObjectIdentifier(parent), index: index)] ?? Crossing()
                crossing.count += 1
                if !label.isEmpty, abs(from - to) == 1 {
                    crossing.labels += 1
                    crossing.lines = max(crossing.lines, label.count)
                    crossing.widest = max(crossing.widest, label.map { width($0, size: smallSize) }.max() ?? 0)
                }
                crossings[Place(parent: ObjectIdentifier(parent), index: index)] = crossing
            }
        }
        return crossings
    }

    static func labelLines(_ label: String) -> [String] { lines(label, size: smallSize, within: 130) }

    private static func gap(_ crossing: Crossing?, isRow: Bool, room: CGFloat) -> CGFloat {
        guard let crossing else { return 12 }
        let room = crossing.labels > 0 ? room : 0
        if isRow { return max(34, crossing.widest > 0 ? crossing.widest + 32 : 0) + CGFloat(min(4, crossing.count - 1)) * 6 + room }
        return 28 + CGFloat(crossing.lines) * 15 + CGFloat(min(2, max(0, crossing.labels - 1))) * 8
            + CGFloat(min(4, crossing.count - 1)) * 4 + room
    }

    // MARK: Sizes

    /// The least each needs, from the inside out.
    private static func measure(_ node: Node, wrap: CGFloat, arrows: [Place: Crossing], room: CGFloat) {
        for child in node.children { measure(child, wrap: wrap, arrows: arrows, room: room) }
        node.gaps = node.children.indices.dropLast().map {
            gap(arrows[Place(parent: ObjectIdentifier(node), index: $0)], isRow: node.kind == .row, room: room)
        }
        let sizes = node.children.map(\.frame.size), gaps = node.gaps.reduce(0, +)
        var size: CGSize
        switch node.kind {
        case .box:
            node.nameLines = lines(node.name, size: nameSize, isBold: true, within: wrap)
            node.detailLines = node.details.flatMap { lines($0, size: smallSize, within: wrap) }
            let widest = (node.nameLines.map { width($0, size: nameSize, isBold: true) }
                + node.detailLines.map { width($0, size: smallSize) }).max() ?? 0
            size = CGSize(
                width: max(92, widest + 24),
                height: max(38, node.loopHeight, CGFloat(node.nameLines.count) * nameLine + CGFloat(node.detailLines.count) * smallLine + 18))
        case .text:
            node.nameLines = ([node.name] + node.details).flatMap { lines($0, size: smallSize, within: wrap * 2.4) }
            size = CGSize(
                width: node.nameLines.map { width($0, size: smallSize) }.max() ?? 0,
                height: CGFloat(node.nameLines.count) * smallLine)
        case .row:
            size = CGSize(width: sizes.map(\.width).reduce(0, +) + node.children.map(\.loopRoom).reduce(0, +) + gaps, height: sizes.map(\.height).max() ?? 0)
        case .column, .group:
            // On both sides, to stay in the middle.
            let widest = zip(sizes, node.children).map { $0.width + $1.loopRoom * 2 }.max() ?? 0
            size = CGSize(width: widest, height: sizes.map(\.height).reduce(0, +) + gaps)
        }
        if node.kind == .group {
            node.nameLines = lines(node.name, size: nameSize, isBold: true, within: max(size.width, wrap * 1.5))
            let title = node.nameLines.map { width($0, size: nameSize, isBold: true) }.max() ?? 0
            size.width = max(size.width, title) + padding * 2
            size.height += padding * 2 + CGFloat(node.nameLines.count) * titleHeight
        }
        node.frame.size = size
    }

    // MARK: Places

    /// `frame` is what it was given, at least what it needs.
    private static func place(_ node: Node, in frame: CGRect) {
        node.frame = frame
        var inside = frame
        if node.kind == .group {
            inside = inside.insetBy(dx: padding, dy: padding)
            inside.origin.y += CGFloat(node.nameLines.count) * titleHeight
            inside.size.height -= CGFloat(node.nameLines.count) * titleHeight
        }
        let children = node.children, gaps = node.gaps.reduce(0, +)
        guard !children.isEmpty else { return }
        if node.kind == .row {
            let spare = inside.width - children.map { $0.frame.width + $0.loopRoom }.reduce(0, +) - gaps
            // Frames fill the row; boxes keep their size, in the middle of it.
            let frames = children.count { $0.kind == .group }
            let tallest = children.filter { $0.kind == .box }.map(\.frame.height).max() ?? 0
            var x = inside.minX + (frames == 0 ? spare / 2 : 0)
            for (index, child) in children.enumerated() {
                let width = child.frame.width + (child.kind == .group ? spare / CGFloat(frames) : 0)
                let height = child.kind == .group ? inside.height : child.kind == .box ? tallest : child.frame.height
                place(child, in: CGRect(x: x, y: inside.midY - height / 2, width: width, height: height))
                x += width + child.loopRoom + (index < node.gaps.count ? node.gaps[index] : 0)
            }
        } else {
            let spare = inside.height - children.map(\.frame.height).reduce(0, +) - gaps
            let widest = children.filter { $0.kind == .box }.map(\.frame.width).max() ?? 0
            var y = inside.minY + max(0, spare / 2)
            for (index, child) in children.enumerated() {
                let width = child.kind == .box ? widest : child.kind == .text ? child.frame.width : inside.width
                place(child, in: CGRect(x: inside.midX - width / 2, y: y, width: width, height: child.frame.height))
                y += child.frame.height + (index < node.gaps.count ? node.gaps[index] : 0)
            }
        }
    }
}
