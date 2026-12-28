import AppKit
import SwiftUI

/// A sent prompt taken apart into what the user typed and the "Add to Message" quotes it
/// carries, so it is drawn with quote bars instead of the `>` marks the model reads.
enum QuotedPrompt {
    enum Part {
        case text(String)
        case quote(ComposerQuote)
    }

    /// The parts of `prompt` in order, or nil when it carries no quote. Only what
    /// `ComposerQuote.prompt` writes counts: a `>` the user typed stays as typed.
    static func parts(of prompt: String) -> [Part]? {
        guard prompt.contains("> From ") else { return nil }
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [Part] = []
        var typed: [Substring] = []
        var hasQuote = false

        func flushTyped() {
            let text = typed.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { parts.append(.text(text)) }
            typed.removeAll()
        }

        var index = 0
        while index < lines.count {
            let startsBlock = index == 0 || lines[index - 1].isEmpty
            if startsBlock, index + 2 < lines.count, lines[index + 1] == ">",
               let source = ComposerQuote.source(fromHeader: lines[index])
            {
                let quoted = lines[(index + 2)...].prefix { $0 == ">" || $0.hasPrefix("> ") }
                let text = quoted.map { $0.dropFirst(2) }.joined(separator: "\n")
                if let quote = ComposerQuote(text: text, origin: source.origin, turnPrompt: source.turnPrompt) {
                    flushTyped()
                    parts.append(.quote(quote))
                    hasQuote = true
                    index = quoted.endIndex
                    continue
                }
            }
            typed.append(lines[index])
            index += 1
        }
        flushTyped()
        return hasQuote ? parts : nil
    }
}

extension TranscriptMarkdown {
    /// A prompt's `parts`: typed text as any prompt's, each quote beside a bar under a small
    /// line saying where it is from.
    static func attributedString(
        forQuotedPrompt parts: [QuotedPrompt.Part],
        typography: TypographySnapshot,
        theme: TranscriptTheme,
        baseWeight: NSFont.Weight?,
        inlineCodeFill: NSColor?
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for part in parts {
            if out.length > 0 {
                // A short line of its own, outside the quote, so the bar doesn't run into the gap.
                out.append(NSAttributedString(string: "\n"))
                out.append(NSAttributedString(
                    string: "\n", attributes: quotedAttributes(font: .systemFont(ofSize: 4), lineHeight: 10)))
            }
            switch part {
            case .text(let text):
                out.append(attributedString(
                    forHumanPrompt: text, typography: typography, theme: theme,
                    baseWeight: baseWeight, inlineCodeFill: inlineCodeFill))
            case .quote(let quote):
                let block = NSMutableAttributedString(string: quote.label + "\n", attributes: quotedAttributes(
                    font: typography.proseNSFont(scale: 0.8, weight: baseWeight),
                    lineHeight: typography.lineHeight(scale: 0.82),
                    color: theme.secondaryForeground,
                    lineBreak: .byTruncatingTail))
                block.append(NSAttributedString(string: quote.text, attributes: quotedAttributes(
                    font: typography.proseNSFont(scale: 0.94, weight: baseWeight),
                    lineHeight: typography.lineHeight(scale: 0.94),
                    color: theme.foreground.withAlphaComponent(0.8))))
                let range = NSRange(location: 0, length: block.length)
                block.addAttribute(.pcodeBlockquoteDepth, value: 1, range: range)
                block.enumerateAttribute(.paragraphStyle, in: range) { value, run, _ in
                    guard let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    else { return }
                    style.firstLineHeadIndent = MarkdownIndent.quoteStep
                    style.headIndent = MarkdownIndent.quoteStep
                    block.addAttribute(.paragraphStyle, value: style, range: run)
                }
                out.append(block)
            }
        }
        return out
    }

    private static func quotedAttributes(
        font: NSFont, lineHeight: CGFloat, color: NSColor = .clear,
        lineBreak: NSLineBreakMode = .byWordWrapping
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = lineBreak
        return [.font: font, .foregroundColor: color, .paragraphStyle: style]
    }
}

/// A waiting prompt's text, its quotes cut to a line each until it lands in the transcript.
struct PendingPromptText: View {
    let text: String
    let font: Font
    let foreground: Color
    let accent: Color
    /// Parts shown; the rest are counted, so a waiting prompt stays small.
    private static let maxParts = 3

    var body: some View {
        if let parts = QuotedPrompt.parts(of: text) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(parts.prefix(Self.maxParts).enumerated()), id: \.offset) { _, part in
                    switch part {
                    case .text(let typed): prose(typed)
                    case .quote(let quote): self.quote(quote)
                    }
                }
                if parts.count > Self.maxParts {
                    Text("+\(parts.count - Self.maxParts) more")
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.5))
                }
            }
        } else {
            prose(text)
        }
    }

    private func prose(_ text: String) -> some View {
        // No picture shows here, so say that one is waiting too.
        Text(PromptImages.displayText(text, namesAllImages: true))
            .font(font)
            .foregroundStyle(foreground.opacity(0.92))
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func quote(_ quote: ComposerQuote) -> some View {
        Text(quote.singleLine)
            .font(.system(size: 12))
            .foregroundStyle(foreground.opacity(0.7))
            .lineLimit(1)
            .padding(.leading, 11)
            .overlay(alignment: .leading) { ComposerQuote.bar(accent) }
    }
}
