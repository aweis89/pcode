import Foundation

/// A cache for one running answer, and what writes it out.
/// The server can replace a row as well as append to it.
/// Finished answers bypass this cache and get one definitive, non-streaming parse.
@MainActor final class AnswerStream {
    private let settler = MarkdownSettler()
    private var settled: [MarkdownBlock] = []
    /// Goes on for a moment after the answer is complete.
    let reveal = AnswerReveal()
    /// An answer longer than this was there before the reader came.
    private static let beginning = 240

    func blocks(for markdown: String) -> [MarkdownBlock] {
        let bytes = markdown.utf8
        let isFirst = settler.fullMarkdown.isEmpty
        if isFirst ? bytes.count <= Self.beginning : !bytes.elementsEqual(settler.fullMarkdown.utf8) {
            reveal.isLive = true
        }
        if !bytes.starts(with: settler.fullMarkdown.utf8) {
            settler.reset()
            settled.removeAll()
        }
        let delta = bytes.dropFirst(settler.fullMarkdown.utf8.count)
        if !delta.isEmpty {
            settled += settler.append(String(decoding: delta, as: UTF8.self))
        }
        return settled + MarkdownBlock.parse(settler.unsettledTail, isStreaming: true)
    }
}

/// The phone's parser decides which boundaries are safe. The shared settler owns
/// the moving parse window, split lines and probe budget, just as on the Mac.
enum TranscriptMarkdown {
    static func parseBlocks(_ markdown: String) -> [MarkdownBlock] { MarkdownBlock.parse(markdown) }

    static func settledPrefix(
        of source: String
    ) -> (blocks: [MarkdownBlock], bytes: Int, retainContext: Bool, openFence: String?) {
        guard source.contains("\n\n") || source.contains("\r\n\r\n") else { return ([], 0, false, nil) }
        var lines = 0, count = 0
        let blocks = MarkdownBlock.parse(source, isStreaming: true) { lines = $0; count = $1 }
        // Offsets refer to the original bytes, not the parser's normalized LF lines.
        var bytes = 0
        for byte in source.utf8 {
            guard lines > 0 else { break }
            bytes += 1
            if byte == 10 { lines -= 1 }
        }
        return (Array(blocks.prefix(count)), bytes, false, nil)
    }
}
