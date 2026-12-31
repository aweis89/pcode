import Foundation

/// Answering what a session asked for (`ask_user`, `notify_user`).
extension Workspace {
    @MainActor
    @discardableResult
    func replyToSessionAttention(_ event: SessionAttention, answer: String, inline: Bool) async -> Bool {
        let sessionID = event.sessionID
        guard !answer.isEmpty, !sessionID.isEmpty,
              let current = resources.attention.bySession[sessionID], current.isPersistentAttention,
              current.id == event.id,
              SessionAttention.load(sessionID: sessionID)?.id == current.id else { return false }
        let existing = panes.first { $0.sessionID == sessionID }
        guard let pane = existing ?? notificationInfo(sessionID: sessionID).flatMap({ open($0, select: false) }),
              pane.sessionID == sessionID else { return false }
        let composer = pane.composer
        // Never queue an answer behind a trust prompt or reconnect. A newly opened
        // pane can take a few seconds to attach, during which the question can change.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while composer.connection == .starting && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard composer.connection == .attached,
              panes.contains(where: { $0 === pane }), pane.sessionID == sessionID,
              resources.attention.bySession[sessionID]?.id == event.id,
              SessionAttention.load(sessionID: sessionID)?.id == event.id else { return false }
        // Keep the composer's one-shot override for the user's next typed prompt.
        var args: [Any] = [answer, composer.sendMode]
        if !event.sentAnswers.isEmpty && (event.toolCallID != nil || event.isPartial || current.isPartial) {
            // Interrupt clears queued messages. Never drop a previous answer to
            // this group just because its next answer arrived immediately.
            if composer.sendMode == "interrupt" { args[1] = "steering" }
            // Have the host check and persist the batch before queueing it. A queued
            // prompt may join a turn long after this window (or this card) is gone.
            let batch = event.sentAnswers.filter { current.sentAnswers[$0.key] == nil }
            guard !batch.isEmpty, current.sentAnswers.allSatisfy({ event.sentAnswers[$0.key] == $0.value }),
                  let data = try? JSONEncoder().encode(batch),
                  let payload = try? JSONSerialization.jsonObject(with: data) else { return false }
            args += [event.id, current.sentAnswers.count, payload]
        }
        let accepted: Bool = await withCheckedContinuation { continuation in
            composer.request("submit", args) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
        guard accepted else { return false }
        if resources.attention.bySession[sessionID]?.id == current.id {
            if event.isPartial { resources.attention.receive(event) } else { resources.attention.dismiss(sessionID) }
        }
        composer.noteUserSubmit()
        return true
    }

    /// A prompt typed under a question is its answer.
    @MainActor
    func settleQuestion(in pane: SessionPane) {
        guard let id = pane.sessionID, let event = resources.attention.question(for: id),
              !resources.attention.notificationWatcher.replyingIDs.contains(event.id) else { return }
        resources.attention.dismiss(id)
    }
}
