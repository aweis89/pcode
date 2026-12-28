import AppKit

/// Live events and journal replay share the same optional `kind:id` source (prompt_source.py).
struct PromptOrigin {
    let kind: String
    let id: String

    init(_ source: String) {
        guard let colon = source.firstIndex(of: ":"), source[..<colon] == "side" || source[..<colon] == "conductor" else {
            kind = source
            id = ""
            return
        }
        kind = String(source[..<colon])
        let suffix = source[source.index(after: colon)...]
        id = suffix.utf8.count <= 128 && suffix.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        } ? String(suffix) : ""
    }
}

/// Presentation only. Never infer authorship from the words in a human prompt.
struct TranscriptEventCard {
    let source: String
    var title: String
    var symbol: String
    var target = ""
    var action = ""
    var preview = ""
    var expanded = true
    var quiet = false
    /// Drawn without a tint, bar or background: it reports, and asks for nothing.
    var neutral = false
    var role: AppPalette.Role?
    var jobCount = 0
    var nonZeroExits = 0

    var isRelay: Bool {
        source == "side" || source == "conductor" || source == "worker_message" || source == "worker_question"
    }

    init?(source rawSource: String, text: String) {
        let origin = PromptOrigin(rawSource)
        let source = origin.kind
        self.source = source
        target = origin.id
        let lines = text.split(separator: "\n", maxSplits: 1)
        let first = lines.first.map(String.init) ?? ""
        preview = first
        switch source {
        case "job":
            // An exit code isn't a verdict (grep, diff and CI watchers all exit 1), so a
            // non-zero one is only named in the text, never called a failure or coloured.
            // A wake may carry more than one notice.
            let notices = text.components(separatedBy: "\n\n").compactMap { part -> String? in
                let line = String(part.prefix { !$0.isNewline })
                guard line.hasPrefix("[j"), line.contains("] "), line.contains(" → ") else { return nil }
                return line
            }
            // The label may hold an arrow of its own; the outcome follows the last one.
            func outcome(_ line: String) -> Substring {
                line.range(of: " → ", options: .backwards).map { line[$0.upperBound...] } ?? ""
            }
            let nonZero = notices.filter { outcome($0).hasPrefix("exit ") && !outcome($0).hasPrefix("exit 0 ") }
            let stopped = notices.filter { outcome($0).hasPrefix("stopped ") }
            let line = nonZero.first ?? stopped.first ?? first
            if let end = line.firstIndex(of: "]"), line.hasPrefix("[j") {
                target = String(line[..<end].dropFirst())
                preview = String(line[end...].dropFirst(2))
                // Outcome first: a narrow row cuts off the end, and the exit code is the only hint.
                if let arrow = preview.range(of: " → ", options: .backwards) {
                    var result = preview[arrow.upperBound...].components(separatedBy: ". Read ")[0]
                    if result.hasSuffix(".") { result.removeLast() }
                    preview = "\(result) · \(preview[..<arrow.lowerBound])"
                }
            }
            jobCount = max(1, notices.count)
            nonZeroExits = nonZero.count
            quiet = !notices.isEmpty && notices.allSatisfy { outcome($0).hasPrefix("exit ") }
            neutral = true
            // The preview already says how it ended; the output is a click away.
            expanded = notices.isEmpty
            if notices.count > 1 {
                title = Self.jobsLabel(count: notices.count, nonZeroExits: nonZeroExits)
                if !stopped.isEmpty { title += " · \(stopped.count) stopped" }
            } else {
                title = stopped.isEmpty ? "Job finished" : "Job stopped"
            }
            symbol = stopped.isEmpty ? "circle" : "stop.circle"
            action = "View output"
        case "handback":
            title = "App handed back"
            symbol = "macwindow.on.rectangle"
            action = "Show apps"
            preview = ""
            expanded = false
            neutral = true
        case "schedule":
            title = "Scheduled follow-up"
            symbol = "clock"
            action = "Schedules"
            expanded = false
        case "conductor":
            title = target.isEmpty ? "From Conductor" : "From session \(target.prefix(8))"
            symbol = "arrow.down.left"
            role = .sideThread
            action = target.isEmpty ? "Open Conductor" : "Open session"
        case "side":
            title = "From side thread"
            symbol = "arrow.turn.down.right"
            role = .sideThread
            action = "Open side thread"
        case "worker", "worker_message", "worker_question":
            target = first
            let question = source == "worker_question"
            quiet = source == "worker"
            let body = lines.dropFirst().first ?? ""
            preview = quiet ? Self.reportPreview(body) : String(body.prefix { !$0.isNewline })
            neutral = quiet
            expanded = !quiet
            title = quiet ? "Agent report" : Self.workerTitle(source, "agent \(target)")
            symbol = question ? "arrow.left" : quiet ? "doc.text" : "arrow.right"
            if !quiet { role = .sideThread }
            action = quiet ? "View report" : "Open agent card"
        case "event_group":
            title = text
            symbol = "square.stack"
            preview = ""
            expanded = false
            neutral = true
            // The label made by `jobsLabel` is all a group carries; whether any is enough here.
            nonZeroExits = text.contains(" non-zero exit") ? 1 : 0
        default: return nil
        }
    }

    static func workerTitle(_ source: String, _ name: String) -> String {
        source == "worker_question" ? "Question from \(name)" : "To \(name)"
    }

    /// A report is one quiet line that opens the worker's thread; it only unfolds in place where
    /// there is no thread to open, or for a search match inside it.
    var isReportLine: Bool { source == "worker" && !expanded }

    /// Name a report by the worker's task, as its row above does, not by an ID shown nowhere else.
    mutating func nameReporter(_ name: String) {
        guard source == "worker", !name.isEmpty else { return }
        title = "Report: " + name
        target = ""
    }

    /// The report's first words, past a heading like `## Summary` that says nothing by itself.
    private static func reportPreview(_ body: Substring) -> String {
        var heading = ""
        for line in body.split(whereSeparator: \.isNewline).prefix(12) {
            guard let plain = BoardTask.plainPreviewLine(String(line)) else { continue }
            if !line.hasPrefix("#") { return plain }
            if heading.isEmpty { heading = plain }
        }
        return heading
    }

    /// How a job ended, for the tooltip and VoiceOver: its title no longer says.
    var spokenOutcome: String { source == "job" && !preview.isEmpty ? ", " + preview : "" }

    static func jobsLabel(count: Int, nonZeroExits: Int) -> String {
        let label = "\(count) job\(count == 1 ? "" : "s") finished"
        guard nonZeroExits > 0 else { return label }
        return label + " · \(nonZeroExits) non-zero exit\(nonZeroExits == 1 ? "" : "s")"
    }
}

extension TranscriptItem {
    var eventCard: TranscriptEventCard? {
        guard !promptSource.isEmpty, case .prompt(_, let text, _) = payload else { return nil }
        return TranscriptEventCard(source: promptSource, text: text)
    }
}

extension ToolGrouper.Projection {
    /// Only adjacent finished jobs roll up. Keep their original IDs and actions on expansion.
    /// Agent reports stay one line each: every line opens its own worker's thread.
    func groupingEvents(open: Set<String>) -> Self {
        // Main-turn prompts carry the branch and navigation anchors. A multi-job
        // wake already has its own compact summary; never merge separate turns.
        func canFold(_ item: TranscriptItem) -> Bool {
            item.promptSource == "job" && !item.isMainTurnPrompt && item.eventCard?.quiet == true
        }
        guard items.indices.dropFirst().contains(where: { canFold(items[$0]) && canFold(items[$0 - 1]) }) else { return self }
        var rows: [TranscriptItem] = []
        var owners = groupIDByRawItemID
        var i = 0
        while i < items.count {
            let item = items[i]
            i += 1
            guard canFold(item), i < items.count,
                  items[i].depth == item.depth, canFold(items[i]) else {
                rows.append(item)
                continue
            }
            let start = i - 1
            while i < items.count, items[i].depth == item.depth, canFold(items[i]) { i += 1 }
            let run = items[start..<i]
            let cards = run.compactMap(\.eventCard)
            let jobs = cards.reduce(0) { $0 + $1.jobCount }
            let nonZeroExits = cards.reduce(0) { $0 + $1.nonZeroExits }
            let label = TranscriptEventCard.jobsLabel(count: jobs, nonZeroExits: nonZeroExits)
            let id = "events-" + item.id
            rows.append(TranscriptItem(id: id, payload: .prompt(label: "", text: label, isSide: false),
                                            revision: UInt64(run.count), depth: item.depth,
                                            isMainTurnPrompt: false, promptSource: "event_group"))
            if open.contains(id) { rows.append(contentsOf: run) }
            else { for child in run { owners[child.id] = id } }
        }
        return Self(items: rows, groupIDByRawItemID: owners, narrationIDByRawItemID: narrationIDByRawItemID)
    }
}
