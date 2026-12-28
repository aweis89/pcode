import Foundation

/// An `svg` block that names its colours (`{{text}}`, `{{accent}}`) and leaves them to the app.
/// One that names none is SVG source someone wants to read, so it stays code.
///
/// `drawing_block.py` reads the same blocks in the terminal.
struct ThemedDrawing: Equatable, Sendable {
    /// Roles, not hues: each app has its own colour for them, and another in light and dark.
    static let colorNames: Set = ["text", "muted", "line", "card", "accent", "info", "success", "warning", "danger"]
    static let maxBytes = 200_000
    /// As tall as a drawing gets in an answer; the rest is for the large view.
    static let maxHeight: CGFloat = 1200

    /// The block's text, as written.
    let source: String
    /// The part of the drawing's own space it shows.
    let box: CGRect
    let title: String?
    /// The words in it, for VoiceOver.
    let words: String
    /// `source` as WebKit will take it.
    private let svg: String

    var size: CGSize { box.size }

    init?(_ source: String) {
        guard source.utf8.count <= Self.maxBytes, source.contains("{{") else { return nil }
        // "--" in a comment is an error in XML, and an easy one to make: `<!-- a --> b -->`.
        var svg = source.replacing(/<!--[\s\S]*?-->/, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !svg.contains("<!DOCTYPE"), !svg.contains("<!ENTITY") else { return nil }
        let names = svg.matches(of: /\{\{(.*?)\}\}/).map { String($0.output.1) }
        guard !names.isEmpty, Set(names).isSubset(of: Self.colorNames) else { return nil }
        let reader = Reader(), parser = XMLParser(data: Data(svg.utf8))
        parser.delegate = reader
        guard parser.parse(), let box = reader.box, 20...4000 ~= box.width, 20...4000 ~= box.height else { return nil }
        if !reader.isNamed, let root = svg.range(of: "<svg") {
            svg.insert(contentsOf: " xmlns=\"http://www.w3.org/2000/svg\"", at: root.upperBound)
        }
        self.source = source
        self.svg = svg
        self.box = box
        title = reader.title
        words = reader.words.joined(separator: ". ")
    }

    /// Its size at `width`, known before anything is drawn. Never larger than its own.
    func fitted(_ width: CGFloat) -> CGSize {
        let scale = min(1, width / size.width, Self.maxHeight / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// The drawing in these colours. `isBacked` puts its card's colour behind it, for when it
    /// is shown or pasted somewhere else.
    func filled(_ colors: [String: String], isBacked: Bool = false) -> String {
        let filled = svg.replacing(/\{\{(\w+)\}\}/) { colors[String($0.output.1)] ?? "currentColor" }
        guard isBacked, let card = colors["card"], let root = filled.firstMatch(of: /<svg\b(?:[^>"']|"[^"]*"|'[^']*')*>/)
        else { return filled }
        let paper = "<rect x=\"\(box.minX)\" y=\"\(box.minY)\" width=\"\(box.width)\" height=\"\(box.height)\" fill=\"\(card)\"/>"
        return filled.replacingCharacters(in: root.range.upperBound..<root.range.upperBound, with: paper)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var box: CGRect?, title: String?, words: [String] = [], isNamed = false
        private var depth = 0, text: String?

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            depth += 1
            if name == "text" || name == "title" { text = "" }
            // Lines of one label.
            if name == "tspan" { text?.append(" ") }
            guard depth == 1 else { return }
            guard name == "svg" else { return parser.abortParsing() }
            isNamed = attributes["xmlns"] != nil
            let numbers = (attributes["viewBox"] ?? "").split { $0 == "," || $0.isWhitespace }.compactMap { Double($0) }
            func length(_ name: String) -> Double? {
                attributes[name].flatMap { Double($0.hasSuffix("px") ? String($0.dropLast(2)) : $0) }
            }
            if numbers.count == 4 {
                box = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            } else if let width = length("width"), let height = length("height") {
                box = CGRect(x: 0, y: 0, width: width, height: height)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text?.append(string) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
            guard name == "text" || name == "title", let said = text?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            else { return }
            text = nil
            guard !said.isEmpty else { return }
            if name == "title", depth == 1 { title = title ?? said } else { words.append(said) }
        }
    }
}
