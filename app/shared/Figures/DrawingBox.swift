import CoreGraphics
import Foundation

/// A box in a drawing whose place and words are known, so it can be pointed at and asked about.
struct DrawingBox: Equatable, Sendable {
    /// In the drawing's own size, from its top left corner.
    var frame: CGRect
    /// What it is in this kind of diagram: a box, a participant, an entity.
    let kind: String
    let name: String
    /// The other words in it, line by line.
    var details: [String] = []
    /// The title of the frame around it.
    var group: String?
    /// What leads to and from it.
    var links: [String] = []

    /// It in words, for a message about it: enough to know which one of `all` is meant.
    func quote(title: String?, among all: [DrawingBox]) -> String {
        var lines = ["the \(kind) “\(name)” in " + (title.map { "the drawing “\($0)”" } ?? "the drawing")]
        lines += details
        if let group { lines.append("Part of: \(group)") }
        if !links.isEmpty { lines.append("Links: " + links.prefix(8).joined(separator: "; ")) }
        let others = all.filter { $0 != self }.map(\.name)
        if title == nil, !others.isEmpty { lines.append("Beside: " + others.prefix(8).joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }
}
