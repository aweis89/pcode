import Foundation
import Markdown

/// The transcript's vertical rhythm: the space around paragraphs, headings and tables.
extension TranscriptMarkdown {
    /// Space after a top-level prose paragraph (~0.78em: 11pt at 14pt, 12pt at 15pt).
    static func paragraphSpacing(fontSize: CGFloat) -> CGFloat {
        (fontSize * 0.78).rounded()
    }

    /// Space above and below a heading: clearly more above than below so it binds to its
    /// section (at 14pt: 20/6 for H1-H2, 15/5 for H3-H6).
    static func headingSpacing(level: Int, fontSize: CGFloat) -> (before: CGFloat, after: CGFloat) {
        level <= 2
            ? ((fontSize * 1.43).rounded(), (fontSize * 0.43).rounded())
            : ((fontSize * 1.07).rounded(), (fontSize * 0.36).rounded())
    }

    // Top-level blocks are separate transcript rows and TextKit 2 drops a row's first
    // `paragraphSpacingBefore` and last `paragraphSpacing`, so the gaps between top-level
    // paragraphs and headings come from row `spacingAfter` instead. These are fixed at the
    // default font size: rows are flattened without typography and a font change doesn't
    // re-flatten, so the gaps stay put while the text inside each row scales.

    /// More than the space between two rows, so the paragraph after a table never reads as
    /// one more of them (nothing else closes a table off).
    static let tableSpacingAfter: CGFloat = 18

    /// Row `spacingAfter` for a table or a prose block: a heading's `after`, else the paragraph gap
    /// (8pt for a list/quote slice split around nested code, which stays list-tight).
    static func rowSpacingAfter(_ block: MarkdownBlock) -> CGFloat {
        if case .table = block { return tableSpacingAfter }
        if case .prose(_, _, let indent, _) = block, indent != .none { return 8 }
        let size = CGFloat(Typography.defaultSize)
        if let level = topLevelHeadingLevel(block) {
            return headingSpacing(level: level, fontSize: size).after
        }
        return paragraphSpacing(fontSize: size)
    }

    /// Minimum `spacingAfter` for the row just before `block` (same message) when `block`
    /// is a top-level heading, so the heading sits closer to its section than to the text
    /// above it; `nil` for anything else.
    static func rowSpacingBefore(_ block: MarkdownBlock) -> CGFloat? {
        guard let level = topLevelHeadingLevel(block) else { return nil }
        return headingSpacing(level: level, fontSize: CGFloat(Typography.defaultSize)).before
    }

    /// Level of a `.prose` block that is a single unindented ATX or setext heading.
    /// Parsed rather than pattern-matched, so a list item ending in a setext underline
    /// (or a `---` rule) isn't mistaken for a heading.
    static func topLevelHeadingLevel(_ block: MarkdownBlock) -> Int? {
        guard case .prose(let markdown, _, let indent, _) = block, indent == .none else { return nil }
        let children = Array(Document(parsing: markdown, options: []).children)
        guard children.count == 1, let heading = children.first as? Heading else { return nil }
        return heading.level
    }
}
