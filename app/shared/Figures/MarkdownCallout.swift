import Foundation

/// A GitHub-style alert: a blockquote whose first line is only `[!NOTE]` or one of its siblings.
enum MarkdownCallout: String, CaseIterable, Sendable {
    case note, tip, important, warning, caution

    /// Shown in place of the marker, so the kind never rests on colour alone.
    var title: String { rawValue.capitalized }

    /// The callout a quote's first `line` names, if that is all it holds.
    init?(line: some StringProtocol) {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("[!"), line.hasSuffix("]") else { return nil }
        self.init(rawValue: line.dropFirst(2).dropLast().lowercased())
    }
}
