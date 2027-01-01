import SwiftUI
import UIKit

/// What a part of some code is, in the order of `KINDS` in `code_colors.py`.
enum CodeKind: Int, CaseIterable, Sendable {
    case keyword, string, comment, number, type, function, property

    init?(_ kind: SyntaxToken.Kind) {
        switch kind {
        case .keyword, .tag: self = .keyword
        case .string, .regex: self = .string
        case .comment: self = .comment
        case .number, .boolean, .constant: self = .number
        case .type: self = .type
        case .function, .builtin: self = .function
        case .property, .attribute: self = .property
        case .plain, .operator, .punctuation, .variable, .inserted, .deleted: return nil
        }
    }

    var color: UIColor { self == .comment ? .secondaryLabel : Self.colors[self] ?? .label }

    // Xcode's, which are dark enough to read on white where the system's are not.
    private static let colors: [CodeKind: UIColor] = [
        .keyword: color(dark: 0xFF7AB2, light: 0x9B2393), .string: color(dark: 0xFC6A5D, light: 0xC41A16),
        .number: color(dark: 0xD0BF69, light: 0x1C00CF), .type: color(dark: 0x5DD8FF, light: 0x0B4F79),
        .function: color(dark: 0x67B7A4, light: 0x326D74), .property: color(dark: 0xB281EB, light: 0x6C36A9),
    ]

    private static func color(dark: UInt32, light: UInt32) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

/// The colors of some code: the Mac finds those of files and diffs, which it has whole, and
/// Prism those of a block in an answer, as it comes in.
struct CodeColors: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        /// In UTF-16 units.
        var range: NSRange
        let kind: CodeKind
    }

    let text: String
    let spans: [Span]

    /// As the Mac packs them: for each, how far it is from the end of the one before, its
    /// length and its kind. What doesn't fit in `length` is left out.
    static func unpacked(_ numbers: [Int], length: Int) -> [Span] {
        var spans: [Span] = []
        var end = 0
        for at in stride(from: 0, to: numbers.count - 2, by: 3) {
            let (gap, size) = (numbers[at], numbers[at + 1])
            guard gap >= 0, size > 0, gap <= length - end, size <= length - end - gap else { break }
            // A kind from a newer pcode shows plain.
            if let kind = CodeKind(rawValue: numbers[at + 2]) {
                spans.append(Span(range: NSRange(location: end + gap, length: size), kind: kind))
            }
            end += gap + size
        }
        return spans
    }

    /// As far as they are known for `text`, which can have grown since, or lost its end: a block
    /// folds, and the line that closes it was part of it until it was whole.
    func spans(for text: String) -> [Span] {
        if text.hasPrefix(self.text) { return spans }
        guard self.text.hasPrefix(text) else { return [] }
        let whole = NSRange(location: 0, length: text.utf16.count)
        return spans.compactMap { span in
            let part = NSIntersectionRange(span.range, whole)
            return part.length > 0 ? Span(range: part, kind: span.kind) : nil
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

    private static func key(_ text: String, _ language: String) -> NSString {
        "\(language)\n\(text)" as NSString
    }

    /// Those found before, so a block that scrolls back into view doesn't show plain first.
    static func known(of text: String, in language: String) -> CodeColors? {
        cache.object(forKey: key(text, language))?.colors
    }

    fileprivate func keep(in language: String) {
        Self.cache.setObject(Box(self), forKey: Self.key(text, language), cost: text.utf16.count + 32 * spans.count)
    }
}

/// Finds colors one piece of code at a time, off the main thread.
actor CodeColorer {
    static let shared = CodeColorer()

    private let prism = PrismJSRuntime()

    /// Nil if whoever asked no longer waits once it is their turn. Those of text that `isGrowing`
    /// aren't kept: there is a version for every few words.
    func colors(of text: String, in language: String, isGrowing: Bool = false) async -> CodeColors? {
        if let known = CodeColors.known(of: text, in: language) { return known }
        guard !Task.isCancelled else { return nil }
        var spans: [CodeColors.Span] = []
        var end = 0
        let tokens = await prism.tokenize(code: text, language: language)
        // Then it stopped early, with nothing that has a color.
        guard !Task.isCancelled else { return nil }
        for token in tokens {
            let range = NSRange(location: end, length: token.content.utf16.count)
            end = range.upperBound
            if let kind = CodeKind(token.kind) { spans.append(.init(range: range, kind: kind)) }
        }
        // Else these are of something else, and every color after that is off.
        guard end == text.utf16.count else { return nil }
        let colors = CodeColors(text: text, spans: spans)
        if !isGrowing { colors.keep(in: language) }
        return colors
    }
}
