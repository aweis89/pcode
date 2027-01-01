import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Matches pcode's `paced_scrollback` preference (`"rows"`, `"typed"`, `"off"`).
enum StreamingPaceMode: String, CaseIterable, Equatable {
    case rows
    case typed
    case off

    /// Read pcode's `preferences.json` (the same file `Preferences.set` writes) as a local
    /// fallback. Unset is `.typed` here and `rows` in a terminal. Live host sessions override this when connected.
    static func loadDefaultFromPreferences(_ preferences: [String: Any] = Preferences.load()) -> StreamingPaceMode {
        (preferences["paced_scrollback"] as? String).flatMap(Self.init(rawValue:)) ?? .typed
    }
}

/// Per-frame Markdown block differ with open-fence detection.
struct StreamingMessageDiffer {
    struct OpenFence: Equatable {
        let prefixThroughOpeningLine: String
        let fenceChar: Character
        let fenceLength: Int
        let language: String?
        let body: String
    }

    struct DiffResult: Equatable {
        let commonPrefixCount: Int
        let newBlocks: [MarkdownBlock]
        let usedOpenFenceFastPath: Bool
    }

    private(set) var rawMarkdown: String = ""
    private(set) var blocks: [MarkdownBlock] = []
    private(set) var lastUpdateUsedOpenFenceFastPath: Bool = false

    private var activeFence: OpenFence?
    private var prefixBlockCountBeforeFence: Int = 0

    mutating func reset() {
        rawMarkdown = ""
        blocks = []
        lastUpdateUsedOpenFenceFastPath = false
        activeFence = nil
        prefixBlockCountBeforeFence = 0
    }

    mutating func update(markdown: String) -> DiffResult {
        if let fence = activeFence,
           prefixBlockCountBeforeFence <= blocks.count,
           markdown.hasPrefix(fence.prefixThroughOpeningLine)
        {
            let suffix = String(markdown.dropFirst(fence.prefixThroughOpeningLine.count))
            if !suffix.contains("\r"),
               !Self.containsClosingFence(in: suffix, fenceChar: fence.fenceChar, fenceLength: fence.fenceLength)
            {
                let rawCode = suffix.hasSuffix("\n") ? String(suffix.dropLast()) : suffix
                let chunks = TranscriptMarkdown.chunkLines(
                    rawCode,
                    maxLines: TranscriptMarkdown.maxCodeLinesPerItem)
                var newBlocks = Array(blocks.prefix(prefixBlockCountBeforeFence))
                newBlocks.reserveCapacity(prefixBlockCountBeforeFence + chunks.count)
                for (idx, chunk) in chunks.enumerated() {
                    newBlocks.append(.codeBlock(
                        language: fence.language,
                        code: chunk,
                        fullCode: rawCode,
                        chunkIndex: idx,
                        totalChunks: chunks.count))
                }
                let common = Self.commonPrefixCount(old: blocks, new: newBlocks)
                rawMarkdown = markdown
                blocks = newBlocks
                activeFence = OpenFence(
                    prefixThroughOpeningLine: fence.prefixThroughOpeningLine,
                    fenceChar: fence.fenceChar,
                    fenceLength: fence.fenceLength,
                    language: fence.language,
                    body: rawCode)
                lastUpdateUsedOpenFenceFastPath = true
                return DiffResult(
                    commonPrefixCount: common,
                    newBlocks: newBlocks,
                    usedOpenFenceFastPath: true)
            }
        }

        let newBlocks = TranscriptMarkdown.parseBlocks(markdown, recoverDrawing: false)
        let common = Self.commonPrefixCount(old: blocks, new: newBlocks)
        rawMarkdown = markdown
        blocks = newBlocks
        lastUpdateUsedOpenFenceFastPath = false

        if let open = Self.detectTrailingOpenFence(in: markdown),
           !open.body.contains("\r"),
           let tailChunkCount = Self.trailingCodeBlockChunkCount(
               in: newBlocks,
               language: open.language,
               expectedFullCode: open.body)
        {
            activeFence = open
            prefixBlockCountBeforeFence = newBlocks.count - tailChunkCount
        } else {
            activeFence = nil
            prefixBlockCountBeforeFence = 0
        }

        return DiffResult(
            commonPrefixCount: common,
            newBlocks: newBlocks,
            usedOpenFenceFastPath: false)
    }

    static func commonPrefixCount(old: [MarkdownBlock], new: [MarkdownBlock]) -> Int {
        let limit = min(old.count, new.count)
        var i = 0
        while i < limit && blocksMatchForDiff(old[i], new[i]) {
            i += 1
        }
        return i
    }

    private static func blocksMatchForDiff(_ lhs: MarkdownBlock, _ rhs: MarkdownBlock) -> Bool {
        switch (lhs, rhs) {
        case (.codeBlock(let l1, let c1, _, let idx1, _, let in1), .codeBlock(let l2, let c2, _, let idx2, _, let in2)):
            return l1 == l2 && c1 == c2 && idx1 == idx2 && in1 == in2
        default:
            return lhs == rhs
        }
    }

    static func detectTrailingOpenFence(in markdown: String) -> OpenFence? {
        var openChar: Character?
        var openLen = 0
        var openLang: String?
        var openBodyStart: String.Index?

        var lineStart = markdown.startIndex
        while lineStart < markdown.endIndex {
            let lineEnd = markdown[lineStart...].firstIndex(of: "\n") ?? markdown.endIndex
            let line = markdown[lineStart..<lineEnd]
            let nextStart = lineEnd < markdown.endIndex ? markdown.index(after: lineEnd) : markdown.endIndex

            if let fc = openChar {
                if isClosingFenceLine(line, fenceChar: fc, fenceLength: openLen) {
                    openChar = nil
                    openLen = 0
                    openLang = nil
                    openBodyStart = nil
                }
            } else if let opened = parseOpeningFenceLine(line) {
                if lineEnd < markdown.endIndex {
                    openChar = opened.char
                    openLen = opened.length
                    openLang = opened.language
                    openBodyStart = nextStart
                }
            }

            lineStart = nextStart
        }

        guard let fc = openChar, let bodyStart = openBodyStart else { return nil }
        let prefix = String(markdown[..<bodyStart])
        let body = String(markdown[bodyStart...])
        return OpenFence(
            prefixThroughOpeningLine: prefix,
            fenceChar: fc,
            fenceLength: openLen,
            language: openLang,
            body: body.hasSuffix("\n") ? String(body.dropLast()) : body)
    }

    private static func containsClosingFence(in suffix: String, fenceChar: Character, fenceLength: Int) -> Bool {
        var lineStart = suffix.startIndex
        while lineStart < suffix.endIndex {
            let lineEnd = suffix[lineStart...].firstIndex(of: "\n") ?? suffix.endIndex
            if isClosingFenceLine(suffix[lineStart..<lineEnd], fenceChar: fenceChar, fenceLength: fenceLength) {
                return true
            }
            lineStart = lineEnd < suffix.endIndex ? suffix.index(after: lineEnd) : suffix.endIndex
        }
        return false
    }

    private static func parseOpeningFenceLine(_ line: Substring) -> (char: Character, length: Int, language: String?)? {
        guard let fc = line.first, fc == "`" || fc == "~" else { return nil }
        var idx = line.startIndex
        var count = 0
        while idx < line.endIndex && line[idx] == fc {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }

        let info = line[idx...].trimmingCharacters(in: .whitespacesAndNewlines)
        if fc == "`" && info.contains("`") { return nil }
        let langToken = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        let normalizedLang = (langToken?.isEmpty == false) ? langToken : nil
        return (fc, count, normalizedLang)
    }

    private static func isClosingFenceLine(_ line: Substring, fenceChar: Character, fenceLength: Int) -> Bool {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex && line[idx] == " " {
            leadingSpaces += 1
            if leadingSpaces > 3 { return false }
            idx = line.index(after: idx)
        }
        var count = 0
        while idx < line.endIndex && line[idx] == fenceChar {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= fenceLength else { return false }
        while idx < line.endIndex {
            let ch = line[idx]
            if ch != " " && ch != "\t" { return false }
            idx = line.index(after: idx)
        }
        return true
    }

    private static func trailingCodeBlockChunkCount(
        in blocks: [MarkdownBlock],
        language: String?,
        expectedFullCode: String
    ) -> Int? {
        guard case .codeBlock(let tailLang, _, let fullCode, let chunkIdx, let totalChunks, let tailIndent) = blocks.last,
              tailIndent == .none,
              tailLang == language,
              fullCode == expectedFullCode,
              chunkIdx == totalChunks - 1,
              totalChunks > 0,
              blocks.count >= totalChunks
        else { return nil }
        return totalChunks
    }
}

/// Settled-block stream replayer that drives `TranscriptDocumentView` at `1×` (regular)
/// or `4×` (accelerated) speed through the exact same reveal queue and conveyor glide used
/// for live sessions.
final class TranscriptStreamReplayer {
    enum Step: Equatable {
        case beginTurn(prompt: String, isSide: Bool)
        case settledMessage(id: String, markdown: String)
        case toolCall(name: String, detail: String, command: String, failed: Bool, exitCode: Int?, elapsed: Double?, id: Int)
        case finishTurn(PeekTurn.Status)
    }

    private weak var documentView: TranscriptDocumentView?
    private let steps: [Step]
    private var nextStepIndex = 0
    private var timer: Timer?
    private let speedMultiplier: Double
    private let stepInterval: TimeInterval
    private let onComplete: (() -> Void)?

    var isRunning: Bool { timer != nil }

    init(
        turns: [PeekTurn],
        documentView: TranscriptDocumentView,
        speedMultiplier: Double = 1.0,
        onComplete: (() -> Void)? = nil
    ) {
        self.documentView = documentView
        self.speedMultiplier = max(0.25, speedMultiplier)
        self.steps = Self.buildSteps(from: turns)
        // Natural cadence per settled block/tool call, scaled by speedMultiplier.
        self.stepInterval = max(0.03, 0.22 / self.speedMultiplier)
        self.onComplete = onComplete
    }

    deinit {
        stop()
    }

    static func buildSteps(from turns: [PeekTurn]) -> [Step] {
        var out: [Step] = []
        for turn in turns {
            out.append(.beginTurn(prompt: turn.prompt, isSide: turn.side))
            for block in turn.blocks {
                switch block {
                case .markdown(let blockID, let text, let toUser):
                    let mark = toUser ? Narration.toUserMarker : "-md-"
                    out.append(.settledMessage(id: "replay-turn-\(turn.id)\(mark)\(blockID)", markdown: text))
                case .steering(_, let text, _):
                    out.append(.beginTurn(prompt: text, isSide: false))
                case .tool(let call):
                    out.append(.toolCall(
                        name: call.name,
                        detail: call.detail,
                        command: call.command,
                        failed: call.failed,
                        exitCode: call.exitCode,
                        elapsed: call.elapsedSeconds,
                        id: call.id))
                }
            }
            out.append(.finishTurn(turn.status))
        }
        return out
    }

    func start() {
        stop()
        guard let documentView else { return }
        nextStepIndex = 0
        documentView.reveals.speedMultiplier = CGFloat(speedMultiplier)
        documentView.setItems([], pinToBottom: true)
        // Fire the first step immediately so replay begins without a blank beat.
        if !stepOnce() {
            onComplete?()
            return
        }
        let t = Timer(timeInterval: stepInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Keep a comfortable reveal queue depth while pinned at bottom (at most 3 queued
            // items ahead). When the user scrolls up, keep advancing so replay still completes.
            if self.documentView?.following.mode == .pinnedToBottom,
               (self.documentView?.reveals.pendingCount ?? 0) > 3
            {
                return
            }
            if !self.stepOnce() {
                if self.documentView?.following.mode == .pinnedToBottom,
                   self.documentView?.isStreamingAnimationActive == true
                {
                    return
                }
                self.stop()
                self.onComplete?()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        documentView?.reveals.speedMultiplier = 1.0
    }

    @discardableResult
    func stepOnce() -> Bool {
        guard let documentView, nextStepIndex < steps.count else {
            return false
        }
        let step = steps[nextStepIndex]
        nextStepIndex += 1
        switch step {
        case .beginTurn(let prompt, let isSide):
            documentView.beginStreamingTurn(prompt: prompt, isSide: isSide, forcePin: false)
        case .settledMessage(let id, let markdown):
            documentView.beginStreamingMessage(id: id)
            documentView.appendStreamingDelta(markdown)
            documentView.finishStreamingMessage()
        case .toolCall(let name, let detail, let command, let failed, let exitCode, let elapsed, let id):
            let call = PeekToolCall(
                id: id,
                name: name,
                detail: detail,
                failed: failed,
                elapsedSeconds: elapsed,
                command: command,
                exitCode: exitCode)
            documentView.appendStreamingToolCall(call)
        case .finishTurn(let status):
            documentView.finishStreamingTurn(status: status)
        }
        return nextStepIndex < steps.count
    }

    /// Run all steps synchronously (for headless unit tests and benchmarks).
    func runAllSynchronously() {
        documentView?.setItems([], pinToBottom: true)
        nextStepIndex = 0
        while stepOnce() {}
    }
}
