import AppKit
import Combine
import SwiftUI

// The /btw drawer's content, drawn natively with the transcript's block views.
// What it shows mirrors `pcode.btw_view` (`question_blocks`, `outcome_blocks`)
// and `pcode.btw_tail` (heading, running status, connection notes), which the
// drawer used to run in a terminal of its own.

// MARK: - Messages sent mid-answer

/// A stretch of a side answer: what the model wrote, or a message the user sent while it ran.
/// The host keeps both in one Markdown text, each message quoted where the model got it
/// (`quoted_steer` in `pcode/aside.py`), which is all a saved thread has to tell them apart by.
struct BtwAnswerPart: Equatable {
    let text: String
    let isFromUser: Bool
    /// Where it lies in the answer, in characters.
    let range: Range<Int>

    private static let marker = "> **You:** "

    var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    /// The run of backticks or tildes `line` opens a code block with, perhaps as a list item.
    private static func openingFence(_ line: Substring) -> Substring? {
        guard let match = line.prefixMatch(of: /\s*(?:(?:[-*+]|\d+[.)])\s+)*(`{3,}|~{3,})/) else { return nil }
        // Backticks again on the same line make it inline code.
        if match.1.first == "`", line[match.range.upperBound...].contains("`") { return nil }
        return match.1
    }

    private static func closes(_ fence: Substring, _ line: Substring) -> Bool {
        let content = line.trimmingCharacters(in: .whitespaces)
        return content.hasPrefix(fence) && content.allSatisfy { $0 == fence.first }
    }

    static func parts(of answer: String) -> [BtwAnswerPart] {
        guard answer.contains(marker) else {
            return [BtwAnswerPart(text: answer, isFromUser: false, range: 0..<answer.count)]
        }
        let lines = answer.split(separator: "\n", omittingEmptySubsequences: false)
        var parts: [BtwAnswerPart] = []
        var written = ""
        var offset = 0
        // The open code fence, where the same words are only an example.
        var fence: Substring?
        func endWritten() {
            guard !written.isEmpty else { return }
            parts.append(BtwAnswerPart(text: written, isFromUser: false, range: (offset - written.count)..<offset))
            written = ""
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if fence == nil, line.hasPrefix(marker), index == 0 || lines[index - 1].isEmpty {
                endWritten()
                let quote = lines[index...].prefix { $0.hasPrefix(">") }
                let message = [line.dropFirst(marker.count)]
                    + quote.dropFirst().map { $0.dropFirst($0.hasPrefix("> ") ? 2 : 1) }
                let end = offset + quote.reduce(0) { $0 + $1.count } + quote.count - 1
                parts.append(BtwAnswerPart(
                    text: message.joined(separator: "\n"), isFromUser: true, range: offset..<end))
                offset = end
                index = quote.endIndex
                // The line break that ends the quote opens what follows.
                if index < lines.count { written = "\n"; offset += 1 }
                continue
            }
            if let open = fence {
                if closes(open, line) { fence = nil }
            } else {
                fence = openingFence(line)
            }
            index += 1
            let text = String(line) + (index < lines.count ? "\n" : "")
            written += text
            offset += text.count
        }
        endWritten()
        return parts
    }
}

// MARK: - Thread → transcript items

enum BtwThread {
    /// When the monotonic clock read zero, fixed once so a running row's start
    /// time doesn't jitter between renders (and so rewrite the row each time).
    static let bootDate = Date(timeIntervalSinceNow: -ProcessInfo.processInfo.systemUptime)

    /// `thread`'s questions as transcript rows, with ids stable across updates
    /// (`btw-<aside id>-…`): each question as an unlabelled side prompt (the
    /// drawer and its header already say it is /btw and where it runs), its answer as
    /// Markdown around any messages sent while it ran, then a running row while it runs (left out when `docked`:
    /// the editor card's status bar shows it there) or why it stopped.
    ///
    /// The answers of `streamedAsideIDs` are left out: `BtwAnswerStreamer` draws
    /// those through the transcript's streaming pipeline, right after their question.
    static func items(
        for thread: [AsideState],
        docked: Bool,
        bootDate: Date = BtwThread.bootDate,
        streamedAsideIDs: Set<String> = []
    ) -> [TranscriptItem] {
        var result: [TranscriptItem] = []
        for (number, aside) in thread.enumerated() {
            let turnPrefix = "turn-\(number)-"
            let prefix = "btw-\(aside.id)-"
            let isStreamed = streamedAsideIDs.contains(aside.id)
            let blocks: [PeekBlock] = isStreamed ? [] : BtwAnswerPart.parts(of: aside.answer).enumerated()
                .compactMap { index, part in
                    let text = part.text.trimmingCharacters(in: .newlines)
                    if text.isEmpty { return nil }
                    return part.isFromUser
                        ? .steering(id: index, text: text, source: "") : .markdown(id: index, text: text)
                }
            let turn = PeekTurn(
                id: number,
                prompt: aside.question,
                blocks: blocks,
                status: .complete,
                side: true)
            var rows = TranscriptItem.flatten(
                turns: [turn],
                includeAnswerActions: !aside.isRunning
            ).map { item -> TranscriptItem in
                let id = item.id.hasPrefix(turnPrefix) ? prefix + item.id.dropFirst(turnPrefix.count) : prefix + item.id
                var payload = item.payload
                if case .prompt(_, let text, _) = payload {
                    payload = .prompt(label: "", text: text, isSide: true)
                }
                return TranscriptItem(
                    id: id, payload: payload, spacingAfter: item.spacingAfter, revision: item.revision, depth: item.depth)
            }
            if isStreamed, let prompt = rows.popLast() {
                // The streamed answer follows its question as closely as a drawn one would.
                rows.append(prompt.withSpacingAfter(12))
            }
            if let call = statusCall(aside, docked: docked, bootDate: bootDate) {
                if !isStreamed, let last = rows.popLast() { rows.append(last.withSpacingAfter(8)) }
                rows.append(TranscriptItem(id: prefix + "status", payload: .tool(call, isExpanded: false), spacingAfter: 18))
            }
            result += rows
        }
        return result
    }

    /// While it runs, what it is doing (`Tail._progress`); once settled, why it
    /// stopped or that there is no answer (`outcome_blocks`); else nothing.
    static func statusCall(
        _ aside: AsideState,
        docked: Bool,
        bootDate: Date
    ) -> PeekToolCall? {
        if aside.isRunning {
            if docked { return nil }
            let activity = aside.activity.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
            // Python's `time.monotonic` and `systemUptime` share a clock on macOS.
            let startedAt = aside.started.map { min(Date(), bootDate.addingTimeInterval($0)) }
            return PeekToolCall(
                id: 0, name: "\(activity.isEmpty ? "Answering" : activity)…", detail: "", failed: false,
                elapsedSeconds: nil, command: "", isRunning: true, startedAt: startedAt)
        }
        let elapsed: Double? = {
            guard let started = aside.started, let finished = aside.finished, finished >= started else { return nil }
            return finished - started
        }()
        if !aside.error.isEmpty {
            return PeekToolCall(
                id: 0, name: aside.status, detail: aside.error, failed: true, elapsedSeconds: elapsed, command: "")
        }
        if BtwAnswerPart.parts(of: aside.answer).allSatisfy({ $0.isFromUser || $0.isBlank }) {
            return PeekToolCall(
                id: 0, name: aside.status, detail: "no answer", failed: false, elapsedSeconds: elapsed, command: "")
        }
        return nil
    }
}

// MARK: - Incremental updates

/// How to bring a document's rows to a new list without `setItems`, which
/// drops the selection and the scroll position: upsert changed and new rows
/// by id and remove gone ones. A reorder resets the whole list instead.
enum TranscriptItemSync {
    enum Step: Equatable {
        case reset
        case remove(String)
        /// Insert at the index, or update in place when the id is already there.
        case upsert(String, at: Int)
    }

    static func plan(from old: [TranscriptItem], to new: [TranscriptItem]) -> [Step] {
        if old.isEmpty { return new.isEmpty ? [] : [.reset] }
        let newIDs = Set(new.map(\.id))
        let kept = old.filter { newIDs.contains($0.id) }
        let oldIDs = Set(old.map(\.id))
        // Nothing in common (another thread) starts over, pinned to the bottom;
        // the rows both lists have must keep their order, or upserts can't place them.
        guard !kept.isEmpty, kept.map(\.id) == new.map(\.id).filter(oldIDs.contains) else {
            return [.reset]
        }
        var steps = old.filter { !newIDs.contains($0.id) }.map { Step.remove($0.id) }
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, item) in new.enumerated() {
            if let previous = oldByID[item.id], signature(previous) == signature(item) { continue }
            steps.append(.upsert(item.id, at: index))
        }
        return steps
    }

    /// Bring `document` to `new`. Rows `preserving` matches belong to someone else (a
    /// streamed answer): they are neither compared nor removed, and new rows land after
    /// the ones following their predecessor.
    static func apply(
        _ new: [TranscriptItem],
        to document: TranscriptDocumentView,
        preserving: (String) -> Bool = { _ in false }
    ) {
        let steps = plan(from: document.rawItems.filter { !preserving($0.id) }, to: new)
        let byID = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for step in steps {
            switch step {
            case .reset:
                document.setItems(new, pinToBottom: true)
                return
            case .remove(let id):
                document.removeItem(id: id)
            case .upsert(let id, let index):
                guard var item = byID[id] else { continue }
                let rawIndex = insertionIndex(of: index, in: new, raw: document.rawItems, preserving: preserving)
                // A row the user expanded stays expanded as it changes.
                if case .tool(let call, false) = item.payload, document.isItemExpanded(id: id) {
                    item = TranscriptItem(
                        id: id, payload: .tool(call, isExpanded: true), spacingAfter: item.spacingAfter,
                        revision: item.revision, depth: item.depth)
                }
                document.upsertItem(item, insertAt: rawIndex)
            }
        }
    }

    /// Where row `index` of `new` goes in the document's `raw` rows: just after the row
    /// before it in `new`, past any preserved rows that follow that one. Without preserved
    /// rows this is `index` itself.
    static func insertionIndex(
        of index: Int,
        in new: [TranscriptItem],
        raw: [TranscriptItem],
        preserving: (String) -> Bool
    ) -> Int {
        guard index > 0, new.indices.contains(index - 1),
              let previous = raw.firstIndex(where: { $0.id == new[index - 1].id })
        else { return index }
        var position = previous + 1
        while position < raw.count, preserving(raw[position].id) {
            position += 1
        }
        return position
    }

    /// What a row draws: equal signatures need no update.
    static func signature(_ item: TranscriptItem) -> String {
        var parts = [item.kind.rawValue, "\(item.spacingAfter)", item.plainText]
        if case .tool(let call, _) = item.payload {
            parts += ["\(call.isRunning)", "\(call.failed)", "\(call.exitCode ?? 0)", "\(call.elapsedSeconds ?? -1)",
                      "\(call.startedAt?.timeIntervalSinceReferenceDate ?? -1)",
                      // A running card shows its line count and newest line, so new output redraws it.
                      call.isRunning ? call.output : ""]
        } else if case .prose(_, _, _, let showCopyButton, _, let quoteCopyText) = item.payload {
            parts.append(showCopyButton ? "copy" : "")
            if let quoteCopyText { parts.append(quoteCopyText) }
        } else if case .answerActions(let copyMarkdown) = item.payload {
            parts.append(copyMarkdown)
        }
        return parts.joined(separator: "\u{1F}")
    }
}

// MARK: - Streaming answers

/// Draws a running /btw answer the way the conversation's answers stream: each update's
/// new text goes to the transcript's settler, which commits only finished Markdown blocks
/// and reveals them at the `paced_scrollback` pace, instead of the whole answer being
/// re-laid out on every snapshot (`btw_view.Written` in the terminal drawer).
///
/// The rest of the thread still syncs by id (`TranscriptItemSync`); the streamed
/// rows (`btw-stream-<aside id>-…`) are preserved there and sit right after their question.
final class BtwAnswerStreamer {
    static let messagePrefix = "btw-stream-"

    /// Each streamed answer as far as it has been fed. These asides' answers are drawn by
    /// streamed rows, so `BtwThread.items` leaves them out.
    private(set) var fed: [String: String] = [:]
    /// The answer streaming now; its message is the document's active stream.
    private(set) var liveID: String?
    /// The live answer's texts so far: one before each tool call, thought or message from
    /// the user, and one after.
    private var textCount = 0
    /// The live answer's latest text is whole; more would be a message of its own.
    private var isTextFinished = false

    static func isStreamRow(_ id: String) -> Bool { id.hasPrefix(messagePrefix) }

    static func messageID(for asideID: String) -> String { messagePrefix + asideID }

    func sync(
        _ asides: [AsideState],
        docked: Bool,
        bootDate: Date = BtwThread.bootDate,
        into document: TranscriptDocumentView
    ) {
        let byID = Dictionary(asides.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        // A streamed answer whose text no longer extends what was fed (or that is gone) is
        // drawn whole again, as `btw_view` redraws when written text changes.
        for (id, text) in fed {
            guard let aside = byID[id] else {
                abandon(id, in: document)
                continue
            }
            let stillMatches = id == liveID ? aside.answer.hasPrefix(text) : aside.answer == text
            if !stillMatches { abandon(id, in: document) }
        }

        let owned = document.rawItems.filter { !Self.isStreamRow($0.id) }
        let startsOver = TranscriptItemSync.plan(
            from: owned, to: rows(asides, docked: docked, bootDate: bootDate)) == [.reset]

        // The live answer takes its new text (and settles) before the other rows sync:
        // settled blocks append at the end, so a follow-up's rows must not be there yet.
        if !startsOver, let id = liveID, let aside = byID[id] {
            feed(aside, reveal: true, into: document)
        }

        // Only the newest question can be answering: a follow-up waits for it.
        var begins = false
        if liveID == nil, let last = asides.last, last.isRunning, fed[last.id] == nil,
           !last.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            liveID = last.id
            fed[last.id] = ""
            begins = true
        }

        var reveal = true
        if startsOver {
            // Starting over (first draw, another thread) drops every streamed row: draw
            // settled answers whole and the running one at once, then follow it live.
            fed = liveID.map { [$0: ""] } ?? [:]
            begins = liveID != nil
            reveal = false
            document.setItems(rows(asides, docked: docked, bootDate: bootDate), pinToBottom: true)
        } else {
            TranscriptItemSync.apply(
                rows(asides, docked: docked, bootDate: bootDate), to: document, preserving: Self.isStreamRow)
        }

        defer { if startsOver { document.landOnLatestAnswer() } }
        guard begins, let id = liveID, let aside = byID[id] else { return }
        textCount = 0
        beginText(of: id, in: document)
        feed(aside, reveal: reveal, into: document)
        if !aside.isRunning {
            // It ended in the update that started over: put back why, which `feed` took away.
            TranscriptItemSync.apply(
                rows(asides, docked: docked, bootDate: bootDate), to: document, preserving: Self.isStreamRow)
        }
    }

    private func beginText(of id: String, in document: TranscriptDocumentView) {
        textCount += 1
        isTextFinished = false
        let messageID = Self.messageID(for: id)
        document.beginStreamingMessage(id: textCount == 1 ? messageID : "\(messageID)-\(textCount)")
    }

    /// Hand the live answer its text since the last feed, and settle it once it's done.
    private func feed(
        _ aside: AsideState,
        reveal: Bool,
        into document: TranscriptDocumentView
    ) {
        let id = aside.id
        let fedCount = fed[id]?.count ?? 0
        for (index, part) in BtwAnswerPart.parts(of: aside.answer).enumerated()
        where part.range.upperBound > fedCount {
            if part.isFromUser {
                finishText(reveal: reveal, in: document)
                document.upsertItem(
                    TranscriptItem(
                        id: "\(Self.messageID(for: id))-steer-\(index)",
                        payload: .prompt(label: "", text: part.text, isSide: true),
                        spacingAfter: 12),
                    reveal: reveal)
                continue
            }
            let delta = String(part.text.dropFirst(max(0, fedCount - part.range.lowerBound)))
            if isTextFinished, !delta.allSatisfy(\.isWhitespace) { beginText(of: id, in: document) }
            if !delta.isEmpty, !isTextFinished { document.appendStreamingDelta(delta, reveal: reveal) }
        }
        fed[id] = aside.answer
        if !aside.isRunning {
            // Gone (or below the answer again) once the rows sync. Copy goes on the last row,
            // which has to be the answer's.
            document.removeItem(id: "btw-\(id)-status")
            // Settles the unfinished tail and puts Copy on the answer like a finished turn.
            document.finishStreamingTurn(status: .complete, reveal: reveal)
            liveID = nil
            return
        }
        if aside.hasMovedOnFromText {
            // Nothing else says the text is over: unfinished, its last words would stay
            // held back and half faded for as long as the tool call takes.
            finishText(reveal: reveal, in: document)
        }
        keepStatusAfterAnswer(of: id, in: document)
    }

    private func finishText(reveal: Bool, in document: TranscriptDocumentView) {
        guard !isTextFinished else { return }
        document.finishStreamingMessage(reveal: reveal)
        isTextFinished = true
    }

    private func rows(_ asides: [AsideState], docked: Bool, bootDate: Date) -> [TranscriptItem] {
        BtwThread.items(for: asides, docked: docked, bootDate: bootDate, streamedAsideIDs: Set(fed.keys))
    }

    /// Stop streaming `id` and take its rows away; `items` draws the answer whole next.
    private func abandon(_ id: String, in document: TranscriptDocumentView) {
        if liveID == id {
            document.finishStreamingMessage(reveal: false)
            liveID = nil
        }
        fed.removeValue(forKey: id)
        let prefix = Self.messageID(for: id) + "-"
        for row in document.rawItems where row.id.hasPrefix(prefix) {
            document.removeItem(id: row.id)
        }
    }

    /// New blocks append at the end, so a running answer's status row (what it is doing,
    /// and for how long) moves back to just below its last streamed block.
    private func keepStatusAfterAnswer(of id: String, in document: TranscriptDocumentView) {
        let statusID = "btw-\(id)-status"
        let prefix = Self.messageID(for: id) + "-"
        let raw = document.rawItems
        guard let statusIndex = raw.firstIndex(where: { $0.id == statusID }),
              let lastBlock = raw.lastIndex(where: { $0.id.hasPrefix(prefix) }),
              statusIndex != lastBlock + 1
        else { return }
        let status = raw[statusIndex]
        document.removeItem(id: statusID)
        document.upsertItem(status, insertAt: statusIndex < lastBlock ? lastBlock : lastBlock + 1)
    }
}

// MARK: - Footer hints

/// The keys pcode's editor answers a thread with: `popup_hints.POPUPS["btw_drawer"]`.
enum BtwHints {
    /// `shortcut_label("\\")` under pcode's default `key_prefix` (ctrl), as a keycap.
    static let defaultNextThreadKey = "⌃\\"

    static func hints(docked: Bool, others: Bool, nextThreadKey: String) -> [Hint] {
        var hints: [Hint] = []
        if !docked { hints.append(Hint(key: "↩", label: "Reply in editor", keep: true)) }
        if others { hints.append(Hint(key: nextThreadKey, label: "Next thread", keep: false)) }
        hints.append(Hint(key: "esc", label: "Close", keep: true))
        return hints
    }

    /// The "Next thread" keycap under the user's `key_prefix`, asked of the
    /// host's own pcode (`prefix_keys.shortcut_label`, `popup_hints.native_keycap`)
    /// so the app never re-implements prefix parsing. Calls back on the main
    /// queue only with a plausible keycap; otherwise the default stays.
    static func loadNextThreadKey(host: String, completion: @escaping (String) -> Void) {
        guard let python = PCode.entryPython(PCode.statePath("hosts/\(host).json")) else { return }
        DispatchQueue.global(qos: .utility).async {
            let script = "from pcode.popup_hints import native_keycap\n"
                + "from pcode.prefix_keys import shortcut_label\n"
                + "print(native_keycap(shortcut_label('\\\\')))"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-I", "-c", script]
            process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return }
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.count <= Hint.keyLimit, !text.contains("\n") else { return }
            DispatchQueue.main.async { completion(text) }
        }
    }
}

// MARK: - Model

/// The drawer's thread, kept up with its host by a `AsideObserver`.
/// Changing `thread` on the same host keeps the connection.
final class BtwThreadModel: ObservableObject {
    let host: String
    @Published var thread: String
    @Published private(set) var store = AsideStore()
    /// Why the stream is not live (`btw_tail`'s note); empty while it is.
    @Published private(set) var note = ""
    @Published private(set) var nextThreadKey = BtwHints.defaultNextThreadKey
    private var observer: AsideObserver?
    /// Only the newest `refreshHints` may set the keycap.
    private var hintsGeneration = 0

    init(host: String, thread: String, initialAsides: [AsideState] = []) {
        self.host = host
        self.thread = thread
        if !initialAsides.isEmpty {
            store.apply(.asides(initialAsides))
        }
        let observer = AsideObserver(
            host: host, socketPath: AsideObserver.socketPath(host: host)
        ) { [weak self] event in
            self?.handle(event)
        }
        self.observer = observer
        observer.start()
        refreshHints()
    }

    /// Seed known side questions so opening or switching threads draws immediately without an empty flash.
    func seed(_ states: [AsideState]) {
        for state in states where !store.asides.contains(where: { $0.id == state.id }) {
            store.apply(.changed(state))
        }
    }

    deinit { observer?.stop() }

    var asides: [AsideState] { store.thread(thread) }

    /// Read the user's prefix again: it may have changed since the drawer opened.
    func refreshHints() {
        hintsGeneration += 1
        let generation = hintsGeneration
        BtwHints.loadNextThreadKey(host: host) { [weak self] key in
            guard let self, self.hintsGeneration == generation, self.nextThreadKey != key else { return }
            self.nextThreadKey = key
        }
    }

    func stop() {
        observer?.stop()
        observer = nil
    }

    private func handle(_ event: AsideObserver.Event) {
        switch event {
        case .message(let message):
            store.apply(message)
        case .note(let text):
            if note != text { note = text }
        }
    }
}

// MARK: - Views

/// The drawer's content: the thread's heading, its rows, any connection note
/// and the editor's key hints.
struct BtwDrawerContent: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var model: BtwThreadModel
    @ObservedObject private var typography = Typography.shared
    var docked: Bool
    var fonts: PickFonts?
    var onFocusTerminal: () -> Void
    var onClose: () -> Void
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil
    /// The transcript's AppKit view once made, so the drawer can tell whether it has the keyboard.
    var onContentView: (NSView) -> Void = { _ in }

    var body: some View {
        let asides = model.asides
        let liveFonts = PickFonts(typography: typography.snapshot)
        VStack(spacing: 0) {
            heading(asides.first, fonts: liveFonts)
            ZStack {
                BtwTranscriptRepresentable(
                    asides: asides,
                    docked: docked,
                    theme: theme,
                    typography: typography,
                    onFocusTerminal: onFocusTerminal,
                    onClose: onClose,
                    onInspectFile: onInspectFile,
                    onMake: onContentView)
                if asides.isEmpty && model.note.isEmpty {
                    Text("Waiting for the side thread…")
                        .foregroundStyle(muted)
                        .font(PickFonts.small(liveFonts, fallbackSize: 12))
                        .allowsHitTesting(false)
                }
            }
            if !model.note.isEmpty {
                Text(model.note)
                    .font(PickFonts.small(liveFonts, fallbackSize: 11))
                    .foregroundStyle(muted)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            let hints = BtwHints.hints(
                docked: docked, others: model.store.threadCount > 1, nextThreadKey: model.nextThreadKey)
            HintBar(hints: hints, fonts: liveFonts, muted: muted)
                .padding(.bottom, 6)
        }
        .environment(\.colorScheme, colorScheme)
    }

    /// `Tail._heading`: the badge, the thread's first question, its label, and a subtle close button.
    @ViewBuilder
    private func heading(_ first: AsideState?, fonts: PickFonts) -> some View {
        HStack(spacing: 6) {
            if let first {
                Text("side")
                    .font(PickFonts.small(fonts, fallbackSize: 11, weight: .semibold))
                    .foregroundStyle(Color.pcodeSideThread)
                    .padding(.horizontal, 5)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.pcodeSideThread.opacity(0.16)))
                Text(Self.excerpt(first.question))
                    .font(PickFonts.small(fonts, fallbackSize: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !first.label.isEmpty {
                    Text("· \(first.label)")
                        .font(PickFonts.small(fonts, fallbackSize: 12))
                        .foregroundStyle(muted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
            }
            Spacer(minLength: 0)
            BtwCloseButton(color: surfaceColors.foreground) {
                onClose()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The question's first line, cut to 80 characters (`conversation_tree.excerpt`).
    static func excerpt(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 80 ? String(trimmed.prefix(79)) + "…" : trimmed
    }

    private var theme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(surfaceColors.background),
            foreground: NSColor(surfaceColors.foreground))
    }

    private var muted: Color { surfaceColors.foreground.opacity(PickTheme.mutedOpacity) }

    private var colorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }
}

/// Subtle double-chevron dismiss button in the `/btw` header.
struct BtwCloseButton: View {
    let color: Color
    let action: () -> Void

    var body: some View {
        SideCardIconButton(
            systemImage: "chevron.right.2", color: color, help: "Close drawer (Esc)",
            label: "Close side thread drawer", action: action)
    }
}

/// Holds the drawer's transcript and answers the drawer's own keys: ⌘W while
/// it has the keyboard closes the drawer (no terminal is there to ask).
final class BtwTranscriptHostView: EmbeddedTranscriptHostView {
    var onClose: (() -> Void)?
    var onNextThread: (() -> Void)?
    var handlesCtrlQ = false

    init(typography: Typography, theme: TranscriptTheme) {
        super.init(typography: typography, theme: theme, typographyTransform: nil)
    }

    /// True while this view, or a view inside it, is the window's first responder.
    var hasKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if hasKeyboard {
            if (flags == .command && key == "w") || (handlesCtrlQ && flags == .control && key == "q"), let onClose {
                onClose()
                return true
            }
            if flags == .control, key == "\\", let onNextThread {
                onNextThread()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct BtwTranscriptRepresentable: FillingRepresentable {
    /// The thread's questions, oldest first (`BtwThread.items` draws them).
    let asides: [AsideState]
    let docked: Bool
    let theme: TranscriptTheme
    let typography: Typography
    var swallowsQToReturnFocus = true
    var handlesCtrlQ = false
    var onFocusTerminal: () -> Void
    var onClose: () -> Void
    var onNextThread: (() -> Void)? = nil
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil
    var onMake: (NSView) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> BtwTranscriptHostView {
        let view = BtwTranscriptHostView(typography: typography, theme: theme)
        context.coordinator.lastTheme = theme
        context.coordinator.lastTypographySnapshot = typography.snapshot
        wire(view)
        context.coordinator.streamer.sync(asides, docked: docked, into: view.scrollView.transcriptDocumentView)
        onMake(view)
        return view
    }

    func updateNSView(_ view: BtwTranscriptHostView, context: Context) {
        let coordinator = context.coordinator
        let snapshot = typography.snapshot
        wire(view)
        if coordinator.lastTheme != theme || coordinator.lastTypographySnapshot != snapshot {
            coordinator.lastTheme = theme
            coordinator.lastTypographySnapshot = snapshot
            view.scrollView.transcriptDocumentView.updateAppearance(typography: snapshot, theme: theme)
            view.scrollView.applyTheme(theme)
        }
        coordinator.streamer.sync(asides, docked: docked, into: view.scrollView.transcriptDocumentView)
    }

    func wire(_ view: BtwTranscriptHostView) {
        view.onClose = onClose
        view.onNextThread = onNextThread
        view.handlesCtrlQ = handlesCtrlQ
        // Esc, plain click or typing in the drawer give the keyboard back
        // (`q` is swallowed in the terminal drawer as in `btw_tail`, not in the native side chat).
        view.scrollView.transcriptDocumentView.swallowsQToReturnFocus = swallowsQToReturnFocus
        view.scrollView.transcriptDocumentView.onReturnFocusToComposer = onFocusTerminal
        view.scrollView.transcriptDocumentView.onInspectFile = onInspectFile
    }

    final class Coordinator {
        var lastTheme: TranscriptTheme?
        var lastTypographySnapshot: TypographySnapshot?
        let streamer = BtwAnswerStreamer()
    }
}
