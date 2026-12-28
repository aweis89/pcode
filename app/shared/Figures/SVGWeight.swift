import Foundation

/// How much an SVG draws once every `<use>` has copied what it names. Ten copies of ten copies,
/// twelve deep, is 2 KB of text and more shapes than any renderer finishes, and WebKit takes
/// gigabytes finding that out.
final class SVGWeight: NSObject, XMLParserDelegate {
    private static let maxCopies = 100_000, maxUses = 20_000, maxDepth = 100

    /// False for one that shouldn't be drawn. One that isn't XML is for the renderer to refuse.
    static func isBearable(_ svg: Data) -> Bool {
        let weight = SVGWeight(), parser = XMLParser(data: svg)
        parser.delegate = weight
        parser.parse()
        return weight.uses <= maxUses && weight.copies(weight.drawn, depth: 0) <= maxCopies
    }

    private struct Part { var elements = 1, names: [String] = [], id: String? }
    private var open: [Part] = [], parts: [String: Part] = [:], uses = 0
    /// What is named by something drawn, rather than only defined.
    private var drawn: [String] = []
    /// The copies each name stands for; nil while being counted.
    private var known: [String: Int?] = [:]

    private func copies(_ names: [String], depth: Int) -> Int {
        guard depth < Self.maxDepth else { return Self.maxCopies + 1 }
        var total = 0
        for name in names {
            if let count = known[name] {
                total += count ?? 0
            } else if let part = parts[name] {
                known[name] = .some(nil)
                let count = part.elements + copies(part.names, depth: depth + 1)
                known[name] = count
                total += count
            }
            if total > Self.maxCopies { return total }
        }
        return total
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        var part = Part(id: attributes["id"])
        if name == "use" || name.hasSuffix(":use"), let link = attributes["href"] ?? attributes["xlink:href"], link.hasPrefix("#") {
            part.names = [String(link.dropFirst())]
            uses += 1
            if uses > Self.maxUses { parser.abortParsing() }
        }
        open.append(part)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let part = open.popLast() else { return }
        if let id = part.id {
            // Which of two with one name is drawn is up to the renderer: count both.
            let other = parts[id]
            parts[id] = Part(elements: part.elements + (other?.elements ?? 0), names: part.names + (other?.names ?? []), id: id)
        }
        switch name {
        case "defs", "symbol": return
        // Drawn through a fill, a stroke or an outline, wherever they are defined.
        case "pattern", "mask", "clipPath", "marker": return drawn += part.names
        default: break
        }
        guard !open.isEmpty else { return drawn += part.names }
        open[open.count - 1].elements += part.elements
        open[open.count - 1].names += part.names
    }
}
