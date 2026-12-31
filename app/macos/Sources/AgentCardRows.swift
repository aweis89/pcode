import AppKit
import Combine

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

extension ToolGrouper {
    /// The line sub-agents delegated together share, from their own rows and what nests under them.
    static func agentReceipt(id: String, of rows: [TranscriptItem], isExpanded: Bool) -> TranscriptItem {
        let entries = rows.compactMap { row -> ToolGroupEntry? in
            guard row.depth == 0, case .tool(let call, _) = row.payload else { return nil }
            return ToolGroupEntry(id: row.id, content: .tool(call), depth: 0)
        }
        return TranscriptItem(
            id: id,
            payload: .toolGroup(ToolGroupPayload(entries: entries, isExpanded: isExpanded, isAgentReceipt: true)),
            spacingAfter: isExpanded ? 4 : rows.last?.spacingAfter ?? 0)
    }
}

extension ToolCardView {
    /// What a closed sub-agent row says after its task: how it ended, or that it waits. Not what
    /// a running one is doing, which the agents section says where the work is (`AgentsTail`).
    static func agentStatusText(for call: PeekToolCall) -> String {
        if call.awaitsAnswer { return "Waiting for an answer" }
        if isEffectivelyRunning(call) { return "" }
        if let prompt = call.workerPrompt, prompt.source == "worker" {
            let result = TranscriptEventCard.reportPreview(prompt.body)
            if !result.isEmpty { return result }
        }
        guard let nested = call.nestedSummary, nested.totalCount > 0 else { return statusLabel(for: call) }
        let tools = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
        return nested.failedCount > 0 ? "\(tools) · \(nested.failedCount) failed" : tools
    }

    /// The task is the subject, not the tool name. One line, whatever its status.
    static func agentRowText(
        for call: PeekToolCall, typography: TypographySnapshot, theme: TranscriptTheme
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
        style.maximumLineHeight = style.minimumLineHeight
        style.lineBreakMode = .byTruncatingTail
        let running = isEffectivelyRunning(call)
        let title = call.delegateTitle
        let text = NSMutableAttributedString(
            string: title.prefix(1).uppercased() + title.dropFirst(),
            attributes: [
                .font: ToolRowHeader.labelFont(typography, weight: .medium),
                .foregroundColor: theme.foreground.withAlphaComponent(running ? 0.94 : 0.82),
                .paragraphStyle: style,
            ])
        let status = agentStatusText(for: call)
        guard !status.isEmpty else { return text }
        text.append(NSAttributedString(
            string: "  " + status,
            attributes: [
                .font: ToolRowHeader.labelFont(typography),
                .foregroundColor: call.awaitsAnswer
                    ? theme.palette.color(.attention)
                    : theme.secondaryForeground.withAlphaComponent(0.68),
                .paragraphStyle: style,
            ]))
        return text
    }
}
