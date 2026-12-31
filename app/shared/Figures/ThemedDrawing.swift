import Foundation

/// An `svg` block that names its colours (`{{text}}`, `{{accent}}`) and leaves them to the app.
/// One that names none is SVG source someone wants to read, such as an icon, so it stays code,
/// unless it is large and has several labels: that is a picture, often a mockup in the real
/// thing's colours, and is drawn in them on white. One written in `LayoutTags` is laid out
/// first, and is then the same as any that names its colours.
///
/// `drawing_block.py` reads the same blocks in the terminal.
struct ThemedDrawing: Equatable, Sendable {
    /// Roles, not hues: each app has its own colour for them, and another in light and dark.
    static let colorNames: Set = ["text", "muted", "line", "card", "accent", "info", "success", "warning", "danger"]
    static let maxBytes = 200_000

    /// The block's text, as written.
    let source: String
    /// The part of the drawing's own space it shows.
    let box: CGRect
    let title: String?
    /// The words in it, for VoiceOver.
    let words: String
    /// Those of `LayoutTags`. An SVG drawn by hand has shapes, but says nothing of what they are.
    let boxes: [DrawingBox]
    /// `source` as WebKit will take it.
    private let svg: String
    /// It names no colours of ours. Made for no background in particular, so it gets white.
    private let hasOwnColors: Bool

    var size: CGSize { box.size }

    init?(_ source: String) {
        guard source.utf8.count <= Self.maxBytes else { return nil }
        guard LayoutTags.isUsed(in: source) else {
            self.init(svg: source, writtenAs: source)
            return
        }
        // Half of it could pass for an SVG, without the boxes.
        guard let tags = LayoutTags(source), let svg = tags.svg() else { return nil }
        self.init(svg: svg, writtenAs: source, title: tags.title, words: tags.words, boxes: tags.boxes)
    }

    private init?(
        svg source: String, writtenAs written: String, title: String? = nil, words: [String]? = nil, boxes: [DrawingBox] = []
    ) {
        // "--" in a comment is an error in XML, and an easy one to make: `<!-- a --> b -->`.
        guard var svg = Self.withoutComments(source), !svg.contains("<!DOCTYPE"), !svg.contains("<!ENTITY"),
              // Left in, a brace that names nothing would reach WebKit.
              !svg.replacing(/\{\{\w{1,16}\}\}/, with: "").contains("{{"),
              case let names = Set(svg.matches(of: /\{\{(\w{1,16})\}\}/).map { String($0.output.1) }),
              names.isSubset(of: Self.colorNames) else { return nil }
        // Often forgotten, and WebKit draws nothing at all without it.
        if svg.contains("xlink:"), !svg.contains("xmlns:xlink"), let root = svg.range(of: "<svg") {
            svg.insert(contentsOf: " xmlns:xlink=\"http://www.w3.org/1999/xlink\"", at: root.upperBound)
        }
        let reader = Reader(), parser = XMLParser(data: Data(svg.utf8))
        parser.delegate = reader
        guard parser.parse(), reader.isWellNamed, let box = reader.box, 20...4000 ~= box.width, 20...4000 ~= box.height,
              !names.isEmpty || Self.isPicture(box, words: reader.words),
              SVGWeight.isBearable(Data(svg.utf8)) else { return nil }
        if reader.namespace == nil, let root = svg.range(of: "<svg") {
            svg.insert(contentsOf: " xmlns=\"\(Reader.svgNamespace)\"", at: root.upperBound)
        }
        self.source = written
        self.svg = svg
        hasOwnColors = names.isEmpty
        self.box = box
        self.boxes = boxes.map {
            var moved = $0
            moved.frame = $0.frame.offsetBy(dx: -box.minX, dy: -box.minY)
            return moved
        }
        self.title = title ?? reader.title
        self.words = (words ?? reader.words).joined(separator: ". ")
    }

    /// `drawing_block.py` has the same numbers.
    private static func isPicture(_ box: CGRect, words: [String]) -> Bool {
        box.width >= 300 && box.height >= 100 && words.count >= 3
    }

    /// The drawing in these colours. `isBacked` puts its card's colour behind it, for when it
    /// is shown or pasted somewhere else.
    func filled(_ colors: [String: String], isBacked: Bool = false) -> String {
        let filled = svg.replacing(/\{\{(\w+)\}\}/) { colors[String($0.output.1)] ?? "currentColor" }
        guard let card = hasOwnColors ? "#ffffff" : isBacked ? colors["card"] : nil, let root = filled.firstMatch(of: /<svg\b(?:[^>"']|"[^"]*"|'[^']*')*>/)
        else { return filled }
        let paper = "<rect x=\"\(box.minX)\" y=\"\(box.minY)\" width=\"\(box.width)\" height=\"\(box.height)\" fill=\"\(card)\"/>"
        return filled.replacingCharacters(in: root.range.upperBound..<root.range.upperBound, with: paper)
    }

    /// Nil if one is never closed.
    private static func withoutComments(_ source: String) -> String? {
        var result = "", rest = source[...]
        while let start = rest.range(of: "<!--") {
            guard let end = rest.range(of: "-->", range: start.upperBound..<rest.endIndex) else { return nil }
            result += rest[..<start.lowerBound]
            rest = rest[end.upperBound...]
        }
        return (result + rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        static let svgNamespace = "http://www.w3.org/2000/svg"

        var box: CGRect?, title: String?, words: [String] = [], namespace: String?
        private var prefixes: Set<String> = [], declared: Set<String> = ["xml", "xmlns"]
        private var depth = 0
        /// The label or title being read, and how deep it started.
        private var text: String?, textDepth = 0
        /// How deep a tooltip or description started, whose words aren't in the picture.
        private var skipped: Int?

        /// WebKit draws nothing if a prefix is undeclared or the root isn't SVG.
        var isWellNamed: Bool { prefixes.isSubset(of: declared) && (namespace ?? Self.svgNamespace) == Self.svgNamespace }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            depth += 1
            for name in [name] + attributes.keys {
                guard let colon = name.firstIndex(of: ":") else { continue }
                prefixes.insert(String(name[..<colon]))
                if name.hasPrefix("xmlns:") { declared.insert(String(name[name.index(after: colon)...])) }
            }
            if depth == 1 {
                guard name == "svg" else { return parser.abortParsing() }
                namespace = attributes["xmlns"]
                box = Self.box(attributes)
            }
            guard skipped == nil else { return }
            if name == "title" || name == "desc" {
                if name == "title", depth == 2, title == nil { (text, textDepth) = ("", depth) } else { skipped = depth }
            } else if text != nil {
                // Each part of a label is a word or a line of its own.
                text?.append(" ")
            } else if name == "text" {
                (text, textDepth) = ("", depth)
            }
        }

        private static func box(_ attributes: [String: String]) -> CGRect? {
            let numbers = (attributes["viewBox"] ?? "").split { $0 == "," || $0.isWhitespace }.compactMap { Double($0) }
            if numbers.count == 4 { return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]) }
            func length(_ name: String) -> Double? {
                attributes[name].flatMap { Double($0.hasSuffix("px") ? String($0.dropLast(2)) : $0) }
            }
            guard let width = length("width"), let height = length("height") else { return nil }
            return CGRect(x: 0, y: 0, width: width, height: height)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if skipped == nil { text?.append(string) }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            defer { depth -= 1 }
            if skipped == depth { skipped = nil }
            guard skipped == nil, let text else { return }
            guard depth == textDepth else { return self.text = text + " " }
            self.text = nil
            let said = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !said.isEmpty else { return }
            if name == "title" { title = said } else { words.append(said) }
        }
    }
}
