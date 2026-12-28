import Foundation

/// An `svg` block of layout tags, which say what a diagram holds and leave the places to us:
///
///     <svg>
///     <group title="Clients" id="c"><row><box>Mac</box><box>iPhone</box></row></group>
///     <box id="r" color="accent">Relay | forwards only</box>
///     <arrow from="c" to="r">dials out</arrow>
///     </svg>
///
/// `svg()` turns it into an ordinary SVG that names its colours, so `ThemedDrawing` does the
/// rest. Read forgivingly, as models write it, but nothing is left out: a block with anything
/// we can't place stays code. `drawing_block.py` reads the same blocks in the terminal.
struct LayoutTags {
    static let maxBytes = 30_000
    static let maxNodes = 60, maxArrows = 40, maxDepth = 12

    final class Node {
        enum Kind { case box, text, row, column, group }

        let kind: Kind
        var id: String?, color: String?
        /// A box's name, a group's title or a caption.
        var name = ""
        /// A box's quieter lines.
        var details: [String] = []
        var children: [Node] = []
        weak var parent: Node?

        // Worked out by `LayoutPlacement`.
        var nameLines: [String] = [], detailLines: [String] = []
        /// The space after each child but the last.
        var gaps: [CGFloat] = []
        var frame = CGRect.zero

        init(_ kind: Kind) { self.kind = kind }

        func contains(_ other: Node) -> Bool {
            var node: Node? = other
            while let known = node {
                if known === self { return true }
                node = known.parent
            }
            return false
        }

        /// It and everything in it, in reading order.
        var all: [Node] { [self] + children.flatMap(\.all) }
    }

    struct Arrow {
        let from: Node, to: Node
        /// Arrows written as one share a line where they can.
        let tag: Int
        var label = ""
        let color: String?, isDashed: Bool, pointsBack: Bool
    }

    let root: Node
    private(set) var arrows: [Arrow] = []
    private(set) var title: String?

    /// Whether this is written in layout tags, well or badly.
    static func isUsed(in source: String) -> Bool {
        source.firstMatch(of: /<(?:row|col|group|box|arrow)[\s>\/]/) != nil
    }

    init?(_ source: String) {
        guard source.utf8.count <= Self.maxBytes, var reader = Reader(source), reader.read() else { return nil }
        root = reader.root
        title = reader.title.isEmpty ? nil : reader.title
        let nodes = root.all
        guard nodes.count <= Self.maxNodes, nodes.contains(where: { $0.kind == .box }) else { return nil }

        var named: [String: Node] = [:]
        for node in nodes {
            guard let id = node.id else { continue }
            // An arrow to one of two would be a guess.
            guard named.updateValue(node, forKey: id) == nil else { return nil }
        }
        for (tag, written) in reader.arrows.enumerated() {
            let from = Self.whole(written.from.compactMap { named[$0] }), to = Self.whole(written.to.compactMap { named[$0] })
            guard !from.isEmpty, !to.isEmpty, written.from.allSatisfy({ named[$0] != nil }),
                  written.to.allSatisfy({ named[$0] != nil }) else { return nil }
            var label = written.label
            for start in from {
                for end in to {
                    // From something to the frame around it has no line to draw.
                    guard start === end || (!start.contains(end) && !end.contains(start)) else { return nil }
                    arrows.append(Arrow(
                        from: start, to: end, tag: tag, label: label, color: written.color, isDashed: written.isDashed,
                        pointsBack: written.pointsBack))
                    label = ""
                }
            }
        }
        guard arrows.count <= Self.maxArrows else { return nil }
    }

    /// Every box of a frame is the frame: one line to it says the same as five.
    private static func whole(_ nodes: [Node]) -> [Node] {
        var group = nodes.first?.parent
        while let known = group, known.kind != .group { group = known.parent }
        guard nodes.count > 1, let group else { return nodes }
        let boxes = group.all.filter { $0.kind == .box }
        return boxes.count == nodes.count && boxes.allSatisfy { box in nodes.contains { $0 === box } } ? [group] : nodes
    }

    /// What it says, for VoiceOver: the boxes in reading order, then what leads where.
    var words: [String] {
        func said(_ node: Node) -> String { node.name.isEmpty ? node.id ?? "" : node.name }
        let names = root.all.map { ([$0.name] + $0.details).filter { !$0.isEmpty }.joined(separator: ", ") }.filter { !$0.isEmpty }
        return names + arrows.map {
            "\(said($0.from)) \($0.pointsBack ? "↔" : "→") \(said($0.to))" + ($0.label.isEmpty ? "" : ": \($0.label)")
        }
    }
}

/// Reads the tags one by one. Not `XMLParser`: a bare `dash`, or a lone `&`, is fine here.
private struct Reader {
    struct Arrow {
        var from: [String], to: [String], label = ""
        var color: String?, isDashed: Bool, pointsBack: Bool
    }

    private static let colors = ThemedDrawing.colorNames.subtracting(["text", "line", "card"])

    let root = LayoutTags.Node(.column)
    var arrows: [Arrow] = [], title = ""
    private var rest: Substring
    /// The tags still open, by name.
    private var open: [String] = []
    private var node: LayoutTags.Node
    /// The words of the box, caption, arrow or title being read.
    private var said: String?

    init?(_ source: String) {
        rest = source[...]
        node = root
    }

    mutating func read() -> Bool {
        while let start = rest.firstIndex(of: "<") {
            guard hear(rest[..<start]) else { return false }
            rest = rest[rest.index(after: start)...]
            if rest.hasPrefix("!--") {
                guard let end = rest.range(of: "-->") else { return false }
                rest = rest[end.upperBound...]
            } else if let first = rest.first, first.isLetter || first == "/" {
                guard let tag = nextTag(), take(tag) else { return false }
            } else if !hear("<") {
                return false
            }
        }
        return rest.allSatisfy(\.isWhitespace) && open.isEmpty && node === root && isClosed
    }

    private var isClosed = false

    /// Words outside anything that shows them would be lost.
    private mutating func hear(_ text: Substring) -> Bool {
        if said != nil {
            said! += text
            return true
        }
        return text.allSatisfy(\.isWhitespace)
    }

    private struct Tag { var name = "", attributes: [String: String] = [:], closes = false, isEmpty = false }

    /// The tag after its `<`. Nil if it never ends.
    private mutating func nextTag() -> Tag? {
        var tag = Tag()
        if rest.first == "/" {
            tag.closes = true
            rest.removeFirst()
        }
        tag.name = String(rest.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == ":" }).lowercased()
        rest = rest.dropFirst(tag.name.count)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard let next = rest.first else { return nil }
            if next == ">" {
                rest.removeFirst()
                return tag
            }
            if next == "/" {
                tag.isEmpty = true
                rest.removeFirst()
                continue
            }
            let name = rest.prefix { !$0.isWhitespace && !"=>/\"'".contains($0) }
            guard !name.isEmpty else { return nil }
            rest = rest.dropFirst(name.count).drop(while: \.isWhitespace)
            var value = "true"
            if rest.first == "=" {
                rest = rest.dropFirst().drop(while: \.isWhitespace)
                if let quote = rest.first, quote == "\"" || quote == "'" {
                    rest.removeFirst()
                    guard let end = rest.firstIndex(of: quote) else { return nil }
                    value = String(rest[..<end])
                    rest = rest[rest.index(after: end)...]
                } else {
                    value = String(rest.prefix { !$0.isWhitespace && $0 != ">" })
                    rest = rest.dropFirst(value.count)
                }
            }
            tag.attributes[name.lowercased()] = value
        }
    }

    private mutating func take(_ tag: Tag) -> Bool {
        if tag.closes { return close(tag.name) }
        guard !isClosed, open.count < LayoutTags.maxDepth, tag.name == "svg" ? open.isEmpty : !open.isEmpty else { return false }
        if said != nil {
            // A line break in a box starts a quieter line; bold and the like is only its words.
            if tag.name == "br" { return hear(open.last == "box" ? "|" : " ") }
            guard ["b", "strong", "i", "em", "tspan", "code"].contains(tag.name) else { return false }
            if !tag.isEmpty { open.append(tag.name) }
            return true
        }
        let id = tag.attributes["id"].map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }
        let color = tag.attributes["color"].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")) }
            .flatMap { Self.colors.contains($0) ? $0 : nil }
        /// Some write the name here instead.
        let named = Self.clean(["title", "label", "name"].lazy.compactMap { tag.attributes[$0] }.first ?? "")
        func add(_ kind: LayoutTags.Node.Kind) -> LayoutTags.Node {
            let new = LayoutTags.Node(kind)
            (new.id, new.color, new.parent) = (id, color, node)
            node.children.append(new)
            return new
        }
        switch tag.name {
        case "svg": break
        case "title": said = ""
        case "row": node = add(.row)
        case "col": node = add(.column)
        case "group":
            node = add(.group)
            node.name = named
        case "box", "text":
            node = add(tag.name == "box" ? .box : .text)
            node.name = named
            said = ""
        case "arrow":
            func ids(_ name: String) -> [String] {
                (tag.attributes[name] ?? "").split { $0 == "," || $0.isWhitespace }.map(String.init)
            }
            func has(_ names: String...) -> Bool { names.contains { !["false", "0", nil].contains(tag.attributes[$0]) } }
            arrows.append(Arrow(
                from: ids("from"), to: ids("to"), label: Self.clean(tag.attributes["label"] ?? ""), color: color,
                isDashed: has("dash", "dashed"), pointsBack: has("both")))
            said = ""
        default: return false
        }
        open.append(tag.name)
        return tag.isEmpty ? close(tag.name) : true
    }

    private mutating func close(_ name: String) -> Bool {
        guard open.popLast() == name else { return false }
        switch name {
        case "svg": isClosed = true
        case "title":
            title = Self.clean(said ?? "")
            said = nil
        case "row", "col", "group": node = node.parent ?? root
        case "box", "text":
            let parts = name == "box" ? (said ?? "").split(separator: "|").map { Self.clean(String($0)) }.filter { !$0.isEmpty }
                : [Self.clean(said ?? "")]
            if let first = parts.first, !first.isEmpty { node.name = first }
            node.details = Array(parts.dropFirst())
            // Nothing to show, so something was misread.
            guard !node.name.isEmpty else { return false }
            node = node.parent ?? root
            said = nil
        case "arrow":
            let label = Self.clean(said ?? "")
            if !label.isEmpty { arrows[arrows.count - 1].label = label }
            said = nil
        default: break
        }
        return true
    }

    private static func clean(_ text: String) -> String {
        var text = text
        if text.contains("&") {
            text = text.replacing(/&#(\d{1,6});/) { Int($0.output.1).flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "" }
            for (name, character) in [("lt", "<"), ("gt", ">"), ("quot", "\""), ("apos", "'"), ("nbsp", " "), ("amp", "&")] {
                text = text.replacingOccurrences(of: "&\(name);", with: character)
            }
        }
        // A control character would make the finished SVG unreadable.
        return text.split { $0.isWhitespace || $0.unicodeScalars.allSatisfy { $0.value < 32 } }.joined(separator: " ")
    }
}
