import Foundation

/// Stage 1 of the settle-then-reveal pipeline (mirrors pcode's `settled_lines()`).
///
/// Buffers incoming `TextDelta`s and commits ONLY settled top-level Markdown blocks that
/// later text cannot mutate — eliminating raw `**bold` / `` `code `` snapping and mid-word
/// line re-wraps. Settled blocks are laid out once at final geometry and then uncovered by
/// `RevealQueue`.
///
/// Keep one owner of the growing string, so appending a token doesn't copy all preceding
/// bytes.
final class MarkdownSettler {
    private(set) var fullMarkdown = ""
    private(set) var lastParsedBlocks: [MarkdownBlock] = []
    private var settledBlockCount = 0
    private var windowStart = 0
    private var tailStart = 0
    private var emittedInWindow = 0
    private var nextProbe = 0
    private var probeOnBlank = false
    private var openFence: String?
    /// Where the last complete line ends, in bytes.
    private(set) var completeLineEnd = 0
    private(set) var streamingParseBytes = 0

    /// Whether the open block is a top-level code fence.
    var isInsideFence: Bool { openFence != nil }

    /// Source of the blocks still open: everything not yet returned by `append`.
    var unsettledTail: String {
        let bytes = fullMarkdown.utf8
        return String(fullMarkdown[bytes.index(bytes.startIndex, offsetBy: tailStart)...])
    }

    var hasUnsettledTail: Bool {
        let bytes = fullMarkdown.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: tailStart)
        return !fullMarkdown[start...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func reset() {
        fullMarkdown = ""
        lastParsedBlocks = []
        settledBlockCount = 0
        windowStart = 0
        tailStart = 0
        emittedInWindow = 0
        nextProbe = 0
        probeOnBlank = false
        openFence = nil
        completeLineEnd = 0
        streamingParseBytes = 0
    }

    func append(_ delta: String) -> [MarkdownBlock] {
        let oldCount = fullMarkdown.utf8.count
        fullMarkdown.append(delta)
        // Only inspect the new bytes, even on very long unterminated lines. Parse through
        // the last LF (including split CRLF), never a partial line such as a lone table pipe.
        guard let lf = delta.utf8.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let end = oldCount + delta.utf8.distance(from: delta.startIndex, to: lf) + 1
        let bytes = fullMarkdown.utf8
        let stop = bytes.index(bytes.startIndex, offsetBy: end)
        let previousEnd = completeLineEnd
        completeLineEnd = end
        if end < nextProbe, let fence = openFence, let marker = fence.utf8.first {
            // A blank inside a long code sample mustn't exhaust the probe budget
            // and hide its closing fence (and the prose after it) until finish().
            // Check newly completed lines only, including split markers and CRLF.
            let from = bytes.index(bytes.startIndex, offsetBy: previousEnd)
            let lines = bytes[from..<stop].split { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }
            guard lines.contains(where: { line in
                let content = line.drop { $0 == UInt8(ascii: " ") }
                return line.count - content.count <= 3 && content.starts(with: fence.utf8)
                    && content.drop { $0 == marker }.allSatisfy {
                        $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t")
                    }
            }) else { return [] }
            nextProbe = 0
        }
        if end < nextProbe {
            guard probeOnBlank else { return [] }
            let suffix = bytes[..<stop].suffix(3)
            guard suffix.suffix(2).elementsEqual("\n\n".utf8) || suffix.elementsEqual("\n\r\n".utf8) else { return [] }
            probeOnBlank = false
        } else {
            // A giant open block (or a window containing reference definitions) must
            // not cost a parse per line. Double the probe interval, allowing one extra
            // probe on a blank line so a long paragraph still settles promptly.
            let size = end - windowStart
            nextProbe = size >= 2048 ? end + size : end
            probeOnBlank = true
        }
        let start = bytes.index(bytes.startIndex, offsetBy: windowStart)
        streamingParseBytes += end - windowStart
        let prefix = TranscriptMarkdown.settledPrefix(of: String(fullMarkdown[start..<stop]))
        openFence = prefix.openFence
        let newlySettled = Array(prefix.blocks.dropFirst(emittedInWindow))
        settledBlockCount += newlySettled.count
        tailStart = max(tailStart, windowStart + prefix.bytes)
        if prefix.bytes > 0 && !prefix.retainContext {
            windowStart += prefix.bytes
            emittedInWindow = 0
            nextProbe = 0
        } else {
            emittedInWindow += newlySettled.count
        }
        return newlySettled
    }

    /// One authoritative parse for final reconciliation, including forward references.
    func finish() -> [MarkdownBlock] {
        lastParsedBlocks = TranscriptMarkdown.parseBlocks(fullMarkdown)
        let remaining = Array(lastParsedBlocks.dropFirst(settledBlockCount))
        settledBlockCount = lastParsedBlocks.count
        tailStart = fullMarkdown.utf8.count
        return remaining
    }
}
