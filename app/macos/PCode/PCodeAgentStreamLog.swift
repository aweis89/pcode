import Foundation

/// One sub-agent's own activity (its streamed text and thinking, and the tool calls nested
/// under its `delegate_task`) recast as a top-level event stream, so an embedded
/// `PCodeTranscriptEventReducer` draws it the way a session pane draws a turn.
///
/// Every mutator returns the events to apply live, in order; `events` holds the same
/// stream for a transcript made later, with consecutive deltas merged.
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

    var isEmpty: Bool { events.isEmpty }

    /// A `ChildText` chunk: `start` begins a new block of its kind.
    mutating func text(_ text: String, thinking: Bool, start: Bool) -> [PCodeHostEvent] {
        guard !text.isEmpty else { return [] }
        var out: [PCodeHostEvent] = []
        if thinking {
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

    private mutating func record(_ new: [PCodeHostEvent]) -> [PCodeHostEvent] {
        for event in new {
            switch (events.last, event) {
            case (.textDelta(let before)?, .textDelta(let delta)):
                events[events.count - 1] = .textDelta(before + delta)
            case (.thinkingDelta(let before)?, .thinkingDelta(let delta)):
                events[events.count - 1] = .thinkingDelta(before + delta)
            case (.commandOutput(let lastID, _, _)?, .commandOutput(let callID, _, _)) where lastID == callID:
                // Each is the whole output so far.
                events[events.count - 1] = event
            default:
                events.append(event)
            }
        }
        if events.count > Self.maxEvents {
            events.removeFirst(Self.maxEvents / 4)
        }
        return new
    }
}
