import Runestone
import SwiftUI
import UIKit

/// The colors of a piece of code that isn't a whole file: a block in an answer, or a diff.
struct CodeColors: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        /// In UTF-16 units.
        var range: NSRange
        let color: UIColor
    }

    let text: String
    let spans: [Span]

    /// As far as they are known for `text`, which can have grown since, or lost its end: a block
    /// folds, and the line that closes it was part of it until it was whole.
    func spans(for text: String) -> [Span] {
        if text.hasPrefix(self.text) { return spans }
        guard self.text.hasPrefix(text) else { return [] }
        let whole = NSRange(location: 0, length: text.utf16.count)
        return spans.compactMap { span in
            let part = NSIntersectionRange(span.range, whole)
            return part.length > 0 ? Span(range: part, color: span.color) : nil
        }
    }

    private final class Box: Sendable {
        let colors: CodeColors
        init(_ colors: CodeColors) { self.colors = colors }
    }

    // NSCache is safe to use from any thread.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    private static func key(_ text: String, _ language: SourceLanguage) -> NSString {
        "\(language.rawValue)\n\(text)" as NSString
    }

    /// Those found before, so a block that scrolls back into view doesn't show plain first.
    static func known(of text: String, in language: SourceLanguage) -> CodeColors? {
        cache.object(forKey: key(text, language))?.colors
    }

    fileprivate func keep(in language: SourceLanguage) {
        Self.cache.setObject(Box(self), forKey: Self.key(text, language), cost: text.utf16.count + 32 * spans.count)
    }
}

/// Finds colors one piece of code at a time, off the main thread.
actor CodeColorer {
    static let shared = CodeColorer()

    /// Longer code shows plain: nobody reads that much of it here.
    private static let longest = 200_000
    private let embedded = EmbeddedLanguages()
    private let theme = SourceTheme(size: 12)

    /// Nil if whoever asked no longer waits once it is their turn. Those of text that `isGrowing`
    /// aren't kept: there is a version for every few words.
    func colors(of text: String, in language: SourceLanguage, isGrowing: Bool = false) -> CodeColors? {
        if let known = CodeColors.known(of: text, in: language) { return known }
        guard !Task.isCancelled else { return nil }
        let colors = CodeColors(text: text, spans: spans(of: text, in: language))
        if !isGrowing { colors.keep(in: language) }
        return colors
    }

    /// The text of each line of a diff that has any colors, by its `id`.
    ///
    /// What was there and what is there now are read apart, hunk by hunk: together they are
    /// no code, and a quote left open by the one would color the other. What is in both gets the
    /// colors it has now. Nil if whoever asked no longer waits.
    func colored(_ lines: [DiffLine], in language: SourceLanguage) -> [Int: AttributedString]? {
        var result: [Int: AttributedString] = [:]
        var hunk: [DiffLine] = []

        func finish() {
            guard !Task.isCancelled else { return }
            for side in [DiffLine.Kind.removed, .added] where hunk.contains(where: { $0.kind == side }) || side == .added {
                let code = hunk.filter { $0.kind == side || $0.kind == .context }
                for (line, spans) in zip(code, lineSpans(of: code.map { String($0.text.dropFirst()) }, in: language))
                where !spans.isEmpty && (line.kind == side || side == .added) {
                    result[line.id] = Self.text(line.text, colored: spans)
                }
            }
            hunk = []
        }

        for line in lines {
            if line.kind == .hunk || line.kind == .note { finish() } else { hunk.append(line) }
        }
        finish()
        return Task.isCancelled ? nil : result
    }

    private static func text(_ line: String, colored spans: [CodeColors.Span]) -> AttributedString {
        var text = AttributedString(line)
        for span in spans {
            // After the `+`, `-` or space it begins with.
            let range = NSRange(location: span.range.location + 1, length: span.range.length)
            if let range = Range(range, in: text) { text[range].swiftUI.foregroundColor = Color(uiColor: span.color) }
        }
        return text
    }

    /// The spans of each of `lines`, from where it begins.
    private func lineSpans(of lines: [String], in language: SourceLanguage) -> [[CodeColors.Span]] {
        var rest = spans(of: lines.joined(separator: "\n"), in: language)[...]
        var start = 0
        return lines.map { line in
            let whole = NSRange(location: start, length: line.utf16.count)
            start = whole.upperBound + 1
            var found: [CodeColors.Span] = []
            while let span = rest.first, span.range.location < whole.upperBound {
                let part = NSIntersectionRange(span.range, whole)
                if part.length > 0 {
                    found.append(.init(
                        range: NSRange(location: part.location - whole.location, length: part.length), color: span.color))
                }
                // One like a long comment goes on in the next line.
                guard span.range.upperBound <= whole.upperBound else { break }
                rest.removeFirst()
            }
            return found
        }
    }

    private func spans(of text: String, in language: SourceLanguage) -> [CodeColors.Span] {
        guard !text.isEmpty, text.utf16.count <= Self.longest else { return [] }
        // Without its tag, PHP is only text. What begins like a page is one.
        let isPage = text.contains("<?") || text.first { !$0.isWhitespace } == "<"
        let opening = language == .php && !isPage ? "<?php\n" : ""
        let highlighter = StringSyntaxHighlighter(theme: theme, language: language.load(), languageProvider: embedded)
        let colored = language.whileParsing { highlighter.syntaxHighlight(opening + text) }
        let skipped = opening.utf16.count
        var spans: [CodeColors.Span] = []
        let range = NSRange(location: skipped, length: colored.length - skipped)
        colored.enumerateAttribute(.foregroundColor, in: range) { value, range, _ in
            guard let color = value as? UIColor, color != theme.textColor else { return }
            spans.append(.init(range: NSRange(location: range.location - skipped, length: range.length), color: color))
        }
        return spans
    }
}
