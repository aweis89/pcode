import Foundation

/// One sub-agent's own activity (its streamed text and thinking, and the tool calls nested
/// under its `delegate_task`) recast as a top-level event stream, so an embedded
/// `PCodeTranscriptEventReducer` draws it the way a session pane draws a turn.
///
/// Every mutator returns the events to apply live, in order; `events` holds the same
/// stream for a transcript made later, with consecutive deltas merged and only each
/// call's latest update kept.
struct PCodeAgentStreamLog: Equatable {
    /// Oldest events are dropped past this, a quarter at a time.
    static let maxEvents = 2_000

    private(set) var events: [PCodeHostEvent] = []
    /// Answer text is streaming (a `.message` closes it).
    private var textOpen = false
    /// The thinking block streaming now, which `.thinking` closes with its whole text.
    private var openThinking: String?
    /// Calls with a row already, whose updates change it in place.
    private var knownCallIDs: Set<String> = []
    /// Where each call's latest update of a kind sits in `events`, to replace it in place:
    /// each is a snapshot, so older ones only crowd the agent's start out of the log.
    private var updateIndex: [String: Int] = [:]

    var isEmpty: Bool { events.isEmpty }

    /// It has events since it last finished: closing it settles what still streams or runs.
    var needsFinish: Bool {
        guard let last = events.last else { return false }
        if case .turnEnded = last { return false }
        return true
    }

    /// A `ChildText` chunk: `start` begins a new block of its kind.
    mutating func text(_ text: String, thinking: Bool, start: Bool) -> [PCodeHostEvent] {
        guard !text.isEmpty else { return [] }
        var out: [PCodeHostEvent] = []
        if thinking {
            // A thought of only whitespace would close as an empty block the reducer
            // never settles (it would pulse forever).
            let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if blank && (start || openThinking == nil) { return [] }
            if textOpen { out += closeText() }
            if start, openThinking != nil { out += closeThinking() }
            openThinking = (openThinking ?? "") + text
            out.append(.thinkingDelta(text))
        } else {
            // Answer text settles a thought in the reducer too; close it here so both agree.
            if openThinking != nil { out += closeThinking() }
            if start, textOpen { out += closeText() }
            textOpen = true
            out.append(.textDelta(text))
        }
        return record(out)
    }

    /// A tool event nested under this agent, already recast to top level. A call's first
    /// row lands after everything streamed so far, so that text and thinking close first.
    mutating func tool(_ event: PCodeHostEvent, callID: String) -> [PCodeHostEvent] {
        var out: [PCodeHostEvent] = []
        let isNewRow = callID.isEmpty || !knownCallIDs.contains(callID)
        if isNewRow {
            out += closeOpenBlocks()
            if !callID.isEmpty { knownCallIDs.insert(callID) }
        }
        out.append(event)
        return record(out)
    }

    /// An update to a row already shown (live output, an edit preview, a dropped output).
    mutating func update(_ event: PCodeHostEvent) -> [PCodeHostEvent] {
        if case .commandOutput(let callID, let command, let output) = event {
            // The transcript shows only the tail of live output; keep no more than that.
            let capped = PCodeTranscriptEventReducer.capTailLines(
                output, maxLines: PCodeTranscriptEventReducer.maxCommandOutputLines)
            return record([.commandOutput(callID: callID, command: command, output: capped)])
        }
        return record([event])
    }

    /// The agent finished: close what streams and settle calls left running.
    mutating func finish(_ status: PCodePeekTurn.Status) -> [PCodeHostEvent] {
        // `turnEnded` settles the open thinking and text in the reducer itself.
        textOpen = false
        openThinking = nil
        return record([.turnEnded(status: status)])
    }

    private mutating func closeOpenBlocks() -> [PCodeHostEvent] {
        closeThinking() + closeText()
    }

    private mutating func closeText() -> [PCodeHostEvent] {
        guard textOpen else { return [] }
        textOpen = false
        // The reducer reads an empty `message` after streamed deltas as "this one is done".
        return [.message(markdown: "")]
    }

    private mutating func closeThinking() -> [PCodeHostEvent] {
        guard let text = openThinking else { return [] }
        openThinking = nil
        return [.thinking(text: text, elapsedSeconds: nil)]
    }

    /// The key an update replaces its predecessor by, or nil for an event that adds.
    private static func updateKey(_ event: PCodeHostEvent) -> String? {
        switch event {
        case .commandOutput(let callID, _, _): return callID.isEmpty ? nil : "out:\(callID)"
        case .editPreview(let callID, _, _, _, _): return callID.isEmpty ? nil : "edit:\(callID)"
        default: return nil
        }
    }

    private mutating func record(_ new: [PCodeHostEvent]) -> [PCodeHostEvent] {
        for event in new {
            if let key = Self.updateKey(event), let index = updateIndex[key] {
                events[index] = event
                continue
            }
            switch (events.last, event) {
            case (.textDelta(let before, _)?, .textDelta(let delta, _)):
                events[events.count - 1] = .textDelta(before + delta)
            case (.thinkingDelta(let before)?, .thinkingDelta(let delta)):
                events[events.count - 1] = .thinkingDelta(before + delta)
            default:
                if let key = Self.updateKey(event) { updateIndex[key] = events.count }
                events.append(event)
            }
        }
        if events.count > Self.maxEvents {
            let dropped = Self.maxEvents / 4
            events.removeFirst(dropped)
            updateIndex = updateIndex.compactMapValues { $0 >= dropped ? $0 - dropped : nil }
        }
        return new
    }
}
