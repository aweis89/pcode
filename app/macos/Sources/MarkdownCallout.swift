import AppKit
import Markdown

/// A GitHub-style alert: a blockquote whose first line is only `[!NOTE]` or one of its siblings.
enum MarkdownCallout: String, CaseIterable {
    case note, tip, important, warning, caution

    /// Shown in place of the marker, so the kind never rests on colour alone.
    var title: String { rawValue.capitalized }

    /// Colour of the title and the bar. A note is the quiet one; the others ask for attention.
    /// They keep one palette's colours whatever the app's: people know a warning as amber, and
    /// some palettes have an orange accent and a purple `attention`.
    func color(in theme: TranscriptTheme) -> NSColor {
        let palette = AppPalette.violet
        switch self {
        case .note: return theme.secondaryForeground
        case .tip: return palette.color(.success)
        case .important: return palette.color(.accent)
        case .warning: return palette.color(.attention)
        case .caution: return palette.color(.error)
        }
    }

    /// Colour of the quote bar at `level`: the callout's own for the outermost, else a quote's.
    static func barColor(_ callout: NSColor?, level: Int) -> NSColor {
        if level == 0, let callout { return callout }
        return NSColor.labelColor.withAlphaComponent(0.20)
    }

    /// The callout `quote` is, or nil for an ordinary quote. A marker with nothing under it
    /// stays the text it is, as on GitHub.
    init?(_ quote: BlockQuote) {
        guard let paragraph = quote.child(at: 0) as? Paragraph, let marker = Self.marker(of: paragraph),
              quote.childCount > 1 || paragraph.childCount > marker.length
        else { return nil }
        self = marker.kind
    }

    /// The marker that is the whole first line of `paragraph`, and how many of its inline
    /// children (with the line break) it takes up.
    static func marker(of paragraph: Paragraph) -> (kind: MarkdownCallout, length: Int)? {
        var line = ""
        var length = 0
        for child in paragraph.inlineChildren {
            length += 1
            if child is SoftBreak || child is LineBreak { break }
            guard let text = child as? Text else { return nil }
            line += text.string
        }
        return kind(ofLine: line).map { ($0, length) }
    }

    /// `text`, a quote without its `>` markers, less the line that only names the callout.
    static func droppingMarker(from text: String) -> String {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        // Indented further, it is code that happens to start like one.
        guard lines.count == 2, !lines[0].hasPrefix("    "), !lines[0].hasPrefix("\t"), kind(ofLine: String(lines[0])) != nil else { return text }
        return lines[1].trimmingCharacters(in: .newlines)
    }

    private static func kind(ofLine line: String) -> MarkdownCallout? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("[!"), line.hasSuffix("]") else { return nil }
        return MarkdownCallout(rawValue: line.dropFirst(2).dropLast().lowercased())
    }
}
