import Foundation

/// What makes a `.toolGroup` row stand for one section of a turn's work: a progress note and
/// the work that followed it, shown as the note's opening words. See "Sections of a running
/// turn" in `dev/quiet-transcript.md`.
struct WorkSection: Equatable {
    /// The note's opening paragraph as plain text, or what else the row stands for.
    let title: String
    /// What the row says once it is open and the note itself follows.
    var openTitle = "Show less"

    static let idPrefix = "work-section-"

    /// A note longer than this (in UTF-8 bytes) is a write-up to read, not a headline.
    static let noteLimit = 600

    /// Named after the note's first row, which keeps its ID for as long as the note is shown.
    static func id(forFirstRowID rowID: String) -> String { idPrefix + rowID }

    /// The headline for a note, or nil when it should stay as written: it is long, or has
    /// code or a table.
    static func title(for note: ArraySlice<TranscriptItem>) -> String? {
        var size = 0
        var opening: String?
        for row in note {
            switch row.payload {
            case .prose(let markdown, _, _, _, _, _):
                size += markdown.utf8.count
                guard size <= noteLimit else { return nil }
                if opening == nil {
                    let lines = markdown.split(whereSeparator: \.isNewline)
                        .compactMap { plainLine(String($0)) }
                    if !lines.isEmpty { opening = lines.joined(separator: " ") }
                }
            case .answerActions: continue
            default: return nil
            }
        }
        return opening
    }

    /// Lines already stripped: every projection asks again for each section of the turn.
    /// `NSCache` is thread-safe, and history is projected off the main thread.
    nonisolated(unsafe) private static let plainLines: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 500
        return cache
    }()

    /// `line` without its Markdown, or nil when nothing readable is left.
    private static func plainLine(_ line: String) -> String? {
        guard line.first?.isLetter != true || line.contains(where: { "*_`[~".contains($0) }) else { return line }
        if let known = plainLines.object(forKey: line as NSString) { return known.length > 0 ? known as String : nil }
        let plain = BoardTask.plainPreviewLine(line)
        plainLines.setObject((plain ?? "") as NSString, forKey: line as NSString)
        return plain
    }
}

extension ToolGrouper.Projection {
    /// Fold each section the turn has moved on from into its headline.
    ///
    /// A section is over once another message follows it in the turn, or when `closed` names
    /// it because one is about to. Work before a turn's first note has no headline and stays,
    /// as do a section with something still running, a reply to a message the user sent
    /// mid-turn, and whatever `staysOutOfFolds`. `held` sections are left alone: the document
    /// holds them while folding would take rows from under the reader.
    ///
    /// Both sets and the row IDs are `WorkSection.id(forFirstRowID:)`.
    func foldingWorkSections(closed: Set<String>, held: Set<String>, expanded: Set<String>) -> Self {
        // Whether a message comes at or after each row, before its turn ends.
        var messageFollows = [Bool](repeating: false, count: items.count + 1)
        for index in items.indices.reversed() {
            let item = items[index]
            messageFollows[index] = Narration.messageID(for: item) != nil
                || (!Self.startsSegment(item) && messageFollows[index + 1])
        }

        var rows: [TranscriptItem] = []
        var foldByRowID: [String: String] = [:]
        var copied = 0
        var awaitingReply = false
        var index = 0
        while index < items.count {
            let start = index
            guard let key = Narration.messageID(for: items[start]) else {
                let item = items[start]
                if item.depth == 0 {
                    if Self.startsSegment(item) {
                        awaitingReply = false
                    } else if case .prompt = item.payload, Self.staysOutOfFolds(item) {
                        awaitingReply = true
                    } else if Narration.isToolLike(item) {
                        awaitingReply = false
                    }
                }
                index += 1
                continue
            }
            var noteEnd = start + 1
            while noteEnd < items.count, Narration.messageID(for: items[noteEnd]) == key { noteEnd += 1 }
            var end = noteEnd
            while end < items.count, Self.belongsToSection(items[end]) { end += 1 }
            index = end
            let isReply = awaitingReply || Narration.isToUser(messageID: key)
            awaitingReply = false

            let id = WorkSection.id(forFirstRowID: items[start].id)
            let work = items[noteEnd..<end]
            guard !isReply, !held.contains(id), messageFollows[end] || closed.contains(id),
                  work.contains(where: Narration.isToolLike), !work.contains(where: Self.isLive),
                  let title = WorkSection.title(for: items[start..<noteEnd])
            else { continue }

            let hidden = items[start..<end]
            let isExpanded = expanded.contains(id)
            rows += items[copied..<start]
            rows.append(TranscriptItem(
                id: id,
                payload: .toolGroup(Self.foldPayload(
                    for: hidden, isExpanded: isExpanded, section: WorkSection(title: title))),
                spacingAfter: 10))
            if isExpanded {
                rows += hidden
            } else {
                for row in hidden { foldByRowID[row.id] = id }
            }
            copied = end
        }
        guard copied > 0 else { return self }
        rows += items[copied...]
        return pointingHiddenRows(foldByRowID, items: rows)
    }

    /// Whether `item`, following a note, is part of that note's section.
    private static func belongsToSection(_ item: TranscriptItem) -> Bool {
        if item.depth > 0 { return true }
        return Narration.messageID(for: item) == nil && !startsSegment(item) && !staysOutOfFolds(item)
    }
}
