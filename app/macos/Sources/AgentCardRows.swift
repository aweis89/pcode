import Combine
import Foundation

/// A sub-agent's row opens its card in the split below the conversation.
enum AgentCardLink: Equatable {
    case closed, open

    var isOpen: Bool { self == .open }
    var clickName: String { isOpen ? "Close card of" : "Open card of" }
}

/// A sub-agent's row and its report open below the conversation instead of unfolding in it.
extension TranscriptDocumentView {
    /// Light the rows of the sub-agents whose cards are open below.
    func followOpenAgentCards(of overview: AgentOverviewState?) {
        openAgentCardsSubscription = overview?.opened.sink { [weak self] opened in
            MainActor.assumeIsolated { self?.setOpenAgentCards(opened) }
        }
        if overview == nil { setOpenAgentCards([]) }
    }

    private func setOpenAgentCards(_ ids: Set<String>) {
        let changed = openAgentCards.symmetricDifference(ids)
        guard !changed.isEmpty else { return }
        openAgentCards = ids
        let rows = changed.map { "call-" + $0 }
        for id in rows { appliedStates.removeValue(forKey: id) }
        mountViews(in: pcodeClipViewportRect)
        for id in rows {
            guard let row = item(withID: id) else { continue }
            accessibilityRowProxies[id]?.setAccessibilityLabel(accessibilityMetadata(for: row).label)
        }
    }

    static func callID(ofRow itemID: String) -> String {
        itemID.hasPrefix("call-") ? String(itemID.dropFirst(5)) : itemID
    }

    func agentCardLink(itemID: String, call: PeekToolCall) -> AgentCardLink? {
        guard call.isDelegate, onToggleAgentCard != nil else { return nil }
        return openAgentCards.contains(Self.callID(ofRow: itemID)) ? .open : .closed
    }

    /// A click on a tool row: a sub-agent opens its card below, anything else expands in place.
    /// One already expanded (search opens the row its match is in) collapses.
    func pressToolRow(id: String) {
        if case .tool(let call, false)? = item(withID: id)?.payload, call.isDelegate,
           let onToggleAgentCard {
            rowPeek.cancel()
            if onToggleAgentCard(Self.callID(ofRow: id)) { return }
            guard call.canExpand else { return }
        }
        toggleToolExpansion(id: id)
    }

    /// Open a worker exchange instead of toggling inline expansion.
    func openThreadLine(_ item: TranscriptItem) -> Bool {
        guard let card = item.eventCard, card.isThreadLine, !folding.isEventToggled(item.id),
              let onOpenEvent else { return false }
        onOpenEvent(card.source, eventTarget(of: item), threadMessageID(for: item))
        return true
    }

    func threadMessageID(for item: TranscriptItem) -> String? {
        guard item.hasWorkerPrompt else { return nil }
        if let row = item.reportingRowID { return "report:" + Self.callID(ofRow: row) }
        return "tool:" + Self.callID(ofRow: item.id)
    }

    private func workerCallID(for item: TranscriptItem) -> String? {
        if let rowID = item.reportingRowID { return Self.callID(ofRow: rowID) }
        guard item.hasWorkerPrompt, let index = rawItemIndexByID[item.id], rawItems.indices.contains(index),
              case .tool(let call, _) = rawItems[index].payload else { return nil }
        return call.workerPrompt?.delegateCallID
    }

    /// What an event's link opens: the reporting call, a schedule by its prompt, or the ID it names.
    func eventTarget(of item: TranscriptItem) -> String {
        if let id = workerCallID(for: item) { return id }
        if item.promptSource == "schedule", case .prompt(_, let text, _) = item.payload { return text }
        return item.eventCard?.target ?? ""
    }

    /// The row's event card, a report named by the task of the sub-agent that wrote it.
    func shownEventCard(_ item: TranscriptItem) -> TranscriptEventCard? {
        guard var card = item.eventCard else { return nil }
        if let id = workerCallID(for: item), let index = rawItemIndexByID[item.reportingRowID ?? "call-" + id],
           rawItems.indices.contains(index), case .tool(let call, _) = rawItems[index].payload {
            if card.source == "worker" {
                card.nameReporter(call.delegateTitle)
            } else if let model = call.workerIdentity?.model, !model.isEmpty {
                card.title = TranscriptEventCard.workerTitle(card.source, WorkerIdentity.shortName(model))
            }
        }
        return card
    }
}
