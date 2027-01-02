import Foundation

enum ThinkingDisplay: String, CaseIterable {
    case shown, autoCollapsed, hidden

    var title: String {
        switch self {
        case .shown: "Show All"
        case .autoCollapsed: "Latest Only"
        case .hidden: "Hide"
        }
    }

    var detail: String {
        switch self {
        case .shown: "Keep every thought open"
        case .autoCollapsed: "Fold earlier thoughts away"
        case .hidden: "Don’t show any thoughts"
        }
    }
}

/// What a turn did between two messages: tool calls and thoughts, in one line however many
/// there were. What the model said is never in it.
struct Work: Identifiable, Equatable {
    let id: String
    var steps: [Row]
    /// Steps the Mac left out.
    var omitted = 0
    var isRunning = false
    /// The answer has begun, below.
    var isAnswering = false
    /// How long the whole turn took, on its last line.
    var seconds: Double?
    /// The turn's only line, so its time is this line's too.
    var isWhole = true

    var thinking = ThinkingDisplay.autoCollapsed
    /// Finished thoughts the model hasn't moved on from (`TranscriptItem.awakeThoughts`).
    var awakeThoughts: Set<String> = []

    func visible(in mode: ThinkingDisplay) -> Work {
        var work = self
        work.thinking = mode
        if mode == .hidden { work.steps.removeAll { $0.kind == "thinking" } }
        return work
    }

    /// Keep the first row's identity as more titles arrive, including while expanded.
    struct InlineThought: Identifiable {
        let first: Row
        var captions: [String]
        var id: String { first.id }
    }

    var inlineThoughts: [InlineThought] {
        guard thinking != .hidden else { return [] }
        var result: [InlineThought] = []
        var joinsTitles = false
        for step in steps where step.kind != "tool" {
            // A warning can close this group without ending the thought streaming above it.
            guard step.kind == "thinking",
                  thinking == .shown || step.state == "running" || awakeThoughts.contains(step.id) else {
                joinsTitles = false
                continue
            }
            if let caption = step.thoughtCaption {
                if caption.isEmpty { continue } // No words yet; keep the previous title.
                if joinsTitles {
                    result[result.count - 1].captions.append(caption)
                } else {
                    result.append(InlineThought(first: step, captions: [caption]))
                }
                joinsTitles = true
            } else {
                result.append(InlineThought(first: step, captions: []))
                joinsTitles = false
            }
        }
        return result
    }

    private var tools: [Row] { steps.filter { $0.kind == "tool" } }

    /// What it is doing now, or did. Never names individual running commands in the scrollback,
    /// so bursts of fast calls stay calm while the Steps sheet lists each one.
    var title: String {
        if isRunning {
            if isAnswering { return "Answering" }
            return tools.isEmpty && omitted == 0 ? "Thinking" : "Working"
        }
        if let time, isWhole { return "Worked \(time)" }
        return actions ?? (seconds == nil ? "Thought" : "Worked")
    }

    /// What goes beside the title: "7 actions, 1 failed". Empty when there is nothing to add.
    var summary: String {
        if isRunning || isWhole && time != nil { return actions ?? "" }
        return time.map { "\($0) in total" } ?? ""
    }

    var hasActions: Bool { actions != nil }

    private var time: String? { seconds.flatMap { $0 >= 1 ? Self.duration($0) : nil } }

    private var actions: String? {
        let count = tools.count + omitted
        guard count > 0 else { return nil }
        let failed = isRunning ? 0 : tools.filter { $0.state == "failed" }.count
        return "\(count) action\(count == 1 ? "" : "s")" + (failed > 0 ? ", \(failed) failed" : "")
    }

    /// Steps as they are listed: the same one several times in a row is told once.
    struct Listed: Identifiable, Equatable {
        var step: Row
        var times = 1
        var id: String { step.id }
    }

    var listed: [Listed] {
        steps.reduce(into: []) { listed, step in
            if step.kind == "tool", let last = listed.last?.step, last.kind == "tool",
               last.name == step.name, last.state == step.state, last.opensSamePlace(as: step) {
                listed[listed.count - 1].times += 1
            } else {
                listed.append(Listed(step: step))
            }
        }
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }
}

extension Row {
    /// Whether both lead to the same lines, or neither anywhere.
    func opensSamePlace(as other: Row) -> Bool {
        guard let mine = sources?.first, let theirs = other.sources?.first else {
            return sources?.first == other.sources?.first
        }
        return mine.isSamePlace(as: theirs)
    }

    /// Like the Mac's ThinkingPayload.caption, only an explicit, plain title qualifies.
    /// A short sentence, a link or a heading with a body still needs the Markdown view.
    var thoughtCaption: String? {
        guard text.utf8.count <= 400 else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if state == "running", line.isEmpty || line == "*" || line == "**" { return "" }
        guard !line.contains(where: \.isNewline) else { return nil }
        let title: Substring
        if let match = line.wholeMatch(of: /\*\*([^*]+)\*{0,2}/) {
            // A strong span may still be arriving, or have been cut off.
            title = match.1
        } else if let match = line.wholeMatch(of: /__([^_]+)__/) {
            title = match.1
        } else if let match = line.wholeMatch(of: /#{1,6}\s+(.+?)(?:\s+#+)?/) {
            title = match.1
        } else {
            return nil
        }
        guard title.count <= 96, title.first != " ", title.last != " " else { return nil }
        let caption = String(title)
        // Only parse ambiguous titles: keep file_names, but don't print literal _emphasis_.
        if title.contains(where: { "*_`[<\\&~".contains($0) }) {
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            guard let parsed = try? AttributedString(markdown: caption, options: options),
                  parsed.characters.elementsEqual(title) else { return nil }
        }
        return caption
    }

    /// A tool call in words, also from a pcode that sends none.
    var name: String {
        label ?? [title, text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// One thing in the conversation as it is shown.
enum TranscriptItem: Identifiable, Equatable {
    case prompt(Row)
    case work(Work)
    case answer(Row)
    case note(Row)

    var id: String {
        switch self {
        case .prompt(let row), .answer(let row), .note(let row): row.id
        case .work(let work): work.id
        }
    }

    /// Whether more of it is still to come.
    var isGrowing: Bool {
        switch self {
        case .prompt(let row), .answer(let row), .note(let row): row.state == "running"
        case .work(let work): work.isRunning
        }
    }

    /// The answer the conversation ends in, and the item to start reading it at: the line of
    /// work above it, which says how long it took, or the answer itself when there is none.
    struct Reading: Equatable {
        let answer: String
        let start: String
    }

    static func reading(of items: [TranscriptItem]) -> Reading? {
        // A passing note after it is not news, as in `items`.
        let last = items.lastIndex { item in
            if case .note(let row) = item { row.state != "done" } else { true }
        }
        guard let last, case .answer(let answer) = items[last] else { return nil }
        if last > 0, case .work(let work) = items[last - 1], work.inlineThoughts.isEmpty {
            return Reading(answer: answer.id, start: work.id)
        }
        return Reading(answer: answer.id, start: answer.id)
    }

    /// Whether the model went back to work after the answer `id`, which so was said on the way.
    /// One that is only gone came back under another name when the phone reconnected.
    static func goesOn(after id: String, in items: [TranscriptItem]) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }), case .answer(let row) = items[index],
              row.final == false else { return false }
        return items[(index + 1)...].contains { item in
            if case .work(let work) = item { work.steps.contains { $0.kind == "tool" } } else { false }
        }
    }

    /// About how much there is to lay out, in letters.
    private var size: Int {
        switch self {
        // A long one is folded.
        case .prompt(let row): 40 + min(row.text.utf8.count, 320)
        case .answer(let row), .note(let row): 40 + row.text.utf8.count
        case .work(let work): 60 + work.inlineThoughts.reduce(0) { $0 + $1.first.text.utf8.count }
        }
    }

    /// Where the turns before `end` begin that make up a few screens, or the first item.
    static func turns(before end: Int, of items: [TranscriptItem]) -> Int {
        var size = 0
        for index in items[..<end].indices.reversed() {
            size += items[index].size
            if size >= 4000, case .prompt = items[index] { return index }
        }
        return 0
    }

    /// The thoughts that stay open when thinking collapses on its own: the latest, over the
    /// calls it led to, until another thought, a message or the end of the turn. As on the Mac
    /// (`movesOnFromThought`), where prose thought in several blocks is one thought
    /// (`thoughtContinued`) and a title starts another.
    private static func awakeThoughts(in rows: [Row]) -> Set<String> {
        var awake: Set<String> = []
        var joinsEarlier = true
        for row in rows.reversed() {
            // Blank text, or a title without words yet, doesn't take the last thought's place.
            if row.kind == "thinking" || row.kind == "answer",
               row.text.allSatisfy(\.isWhitespace) || row.kind == "thinking" && row.thoughtCaption == "" { continue }
            switch row.kind {
            case "thinking":
                let isTitle = row.thoughtCaption != nil
                guard awake.isEmpty || joinsEarlier && !isTitle else { return awake }
                awake.insert(row.id)
                joinsEarlier = !isTitle && row.text.first { !$0.isWhitespace }.map { !"*_#".contains($0) } == true
            case "prompt", "answer": return awake
            case "note" where ["failed", "stopped"].contains(row.state): return awake
            default: if !awake.isEmpty { return awake }
            }
        }
        return awake
    }

    /// The rows with the work between two messages folded together. `isWaiting` when a message is still
    /// to be taken: what is thought about it comes after it, so nothing is shown yet.
    static func items(
        _ rows: [Row], isWorking: Bool, isWaiting: Bool = false, thinking: ThinkingDisplay = .autoCollapsed
    ) -> [TranscriptItem] {
        let rows = thinking == .hidden ? rows.filter { $0.kind != "thinking" } : rows
        var items: [TranscriptItem] = []
        var steps: [Row] = []
        var omitted = 0
        /// The current turn's lines of work so far.
        var lines: [Int] = []
        let awake = isWorking && thinking == .autoCollapsed ? awakeThoughts(in: rows) : []

        func fold(
            seconds: Double? = nil, isRunning: Bool = false, isAnswering: Bool = false, joins: Bool = false
        ) {
            defer { steps = []; omitted = 0 }
            // Notes alone are not work: there is nothing to fold them behind.
            if omitted == 0, !isRunning, steps.allSatisfy({ $0.kind == "note" }) {
                items += steps.map { .note($0) }
                return
            }
            // Steps after the answer they belong to join the ones before it.
            // Not while a thought among them is open: it would move above that answer.
            if joins, !isRunning, !steps.contains(where: { awake.contains($0.id) }), case .answer(let answer) = items.last,
               answer.final == true, items.count > 1, case .work(var work) = items[items.count - 2] {
                work.steps += steps
                items[items.count - 2] = .work(work)
                return
            }
            lines.append(items.count)
            // Named by what comes before it, so it stays itself as steps come in.
            items.append(.work(Work(
                id: "work after \(items.last?.id ?? "")", steps: steps, omitted: omitted,
                isRunning: isRunning, isAnswering: isAnswering, seconds: seconds, thinking: thinking,
                awakeThoughts: awake)))
        }

        // A passing note after it doesn't end an answer still coming in.
        let last = rows.lastIndex { !($0.kind == "note" && $0.state == "done") }
        for (index, row) in rows.enumerated() {
            switch row.kind {
            case "prompt":
                fold(joins: true)
                // Not at what the user said during one, which has no turn of its own.
                if row.turn != nil { lines = [] }
                items.append(.prompt(row))
                omitted = row.omitted ?? 0
            case "answer" where row.final != false:
                fold()
                // A turn says how long it took once, on its last line of work.
                if let seconds = row.seconds {
                    let worked = lines.filter { if case .work(let work) = items[$0] { work.hasActions } else { false } }
                    let named = worked.isEmpty ? lines.suffix(1) : worked
                    for line in named {
                        guard case .work(var work) = items[line] else { continue }
                        work.isWhole = named.count == 1
                        if line == named.last { work.seconds = seconds }
                        items[line] = .work(work)
                    }
                    // A job can start the next turn, which has no prompt to tell it by.
                    lines = []
                }
                items.append(.answer(row))
            case "answer" where index == last:
                // It may yet turn out to be progress, but it reads as the answer until then.
                fold(isRunning: isWorking && (!steps.isEmpty || omitted > 0), isAnswering: true)
                items.append(.answer(row))
                return items + rows[(index + 1)...].map { .note($0) }
            case "answer":
                // Said on the way.
                fold()
                items.append(.answer(row))
            case "note" where ["failed", "stopped", "warning"].contains(row.state):
                fold(joins: true)
                items.append(.note(row))
            default:
                steps.append(row)
            }
        }
        // A fork's note of where it came from is no work either.
        let hasBegun = steps.contains { $0.kind != "note" }
        fold(isRunning: isWorking && (hasBegun || !isWaiting), joins: true)
        return items
    }
}
