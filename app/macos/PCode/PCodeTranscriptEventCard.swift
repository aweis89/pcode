import AppKit

/// Presentation only. Never infer authorship from the words in a human prompt.
struct PCodeTranscriptEventCard {
    let source: String
    var title: String
    var symbol: String
    var target = ""
    var action = ""
    var preview = ""
    var expanded = true
    var quiet = false
    var tint: NSColor?

    init?(source: String, text: String) {
        self.source = source
        let lines = text.split(separator: "\n", maxSplits: 1)
        let first = lines.first.map(String.init) ?? ""
        preview = first
        switch source {
        case "job":
            // A wake may carry more than one notice. Don't fold a failure into a success.
            let notices = text.components(separatedBy: "\n\n").compactMap { part -> String? in
                let line = String(part.prefix { !$0.isNewline })
                guard line.hasPrefix("[j"), line.contains("] "), line.contains(" → ") else { return nil }
                return line
            }
            let failed = notices.first { $0.contains(" → exit ") && !$0.contains(" → exit 0 after ") }
            let stopped = notices.first { $0.contains(" → stopped ") }
            let line = failed ?? stopped ?? first
            if let end = line.firstIndex(of: "]"), line.hasPrefix("[j") {
                target = String(line[..<end].dropFirst())
                preview = String(line[end...].dropFirst(2)).components(separatedBy: ". Read ")[0]
            }
            quiet = !notices.isEmpty && notices.allSatisfy { $0.contains(" → exit 0 after ") }
            // The title and tint already say how it ended; the output is a click away.
            expanded = notices.isEmpty
            title = failed != nil ? "Job failed" : stopped != nil ? "Job stopped" : "Job finished"
            if notices.count > 1 {
                title = quiet ? "\(notices.count) jobs finished" : "\(title) · \(notices.count) jobs"
            }
            symbol = failed != nil ? "xmark.circle.fill" : stopped != nil ? "stop.circle" : "checkmark.circle"
            tint = failed != nil ? .systemRed : stopped != nil ? .systemOrange : .systemGreen
            action = "View output"
        case "schedule":
            title = "Scheduled follow-up"
            symbol = "clock"
            action = "Schedules"
            expanded = false
        case "conductor":
            title = "From Conductor"
            symbol = "point.3.connected.trianglepath.dotted"
            action = "Conductor"
        case "side":
            title = "From side thread"
            symbol = "arrow.turn.down.right"
            tint = .systemOrange
            action = "Side thread"
        case "worker", "worker_message", "worker_question":
            target = first
            preview = lines.dropFirst().first.map { String($0.prefix { !$0.isNewline }) } ?? ""
            let question = source == "worker_question"
            quiet = source == "worker"
            expanded = !quiet
            title = question ? "Agent question" : quiet ? "Agent report" : "Message to agent"
            symbol = question ? "questionmark.circle.fill" : quiet ? "doc.text" : "bubble.left"
            if question { tint = .systemOrange }
            action = question ? "Answer" : quiet ? "View report" : "View agent"
        case "event_group":
            title = text
            symbol = "square.stack"
            preview = ""
            expanded = false
        default: return nil
        }
    }
}

extension PCodeTranscriptItem {
    var eventCard: PCodeTranscriptEventCard? {
        guard !promptSource.isEmpty, case .prompt(_, let text, _) = payload else { return nil }
        return PCodeTranscriptEventCard(source: promptSource, text: text)
    }
}

extension PCodeToolGrouper.Projection {
    /// Only adjacent routine events can roll up. Keep their original IDs and actions on expansion.
    func groupingEvents(open: Set<String>) -> Self {
        // Main-turn prompts carry the branch and navigation anchors. A multi-job
        // wake already has its own compact summary; never merge separate turns.
        func canFold(_ item: PCodeTranscriptItem) -> Bool {
            !item.isMainTurnPrompt && item.eventCard?.quiet == true
        }
        guard items.indices.dropFirst().contains(where: { canFold(items[$0]) && canFold(items[$0 - 1]) }) else { return self }
        var rows: [PCodeTranscriptItem] = []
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
            let jobs = run.filter { $0.promptSource == "job" }.count
            let reports = run.count - jobs
            let label = [jobs > 0 ? "\(jobs) job\(jobs == 1 ? "" : "s") finished" : nil,
                         reports > 0 ? "\(reports) agent report\(reports == 1 ? "" : "s")" : nil]
                .compactMap { $0 }.joined(separator: " · ")
            let id = "events-" + item.id
            rows.append(PCodeTranscriptItem(id: id, payload: .prompt(label: "", text: label, isSide: false),
                                            revision: UInt64(run.count), depth: item.depth,
                                            isMainTurnPrompt: false, promptSource: "event_group"))
            if open.contains(id) { rows.append(contentsOf: run) }
            else { for child in run { owners[child.id] = id } }
        }
        return Self(items: rows, groupIDByRawItemID: owners, narrationIDByRawItemID: narrationIDByRawItemID)
    }
}
