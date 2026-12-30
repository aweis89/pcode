import Combine
import Foundation

/// Which sessions want attention (`notify_user`), their alerts, and messages passing between
/// sessions, shared by every window.
final class SessionAttentionStore: ObservableObject {
    let notificationWatcher = NotificationWatcher()
    @Published private(set) var trafficCues: [String: SessionTraffic.Cue] = [:]
    /// Active `notify_user` attention flags persisted per session (`attention.json`).
    @Published private(set) var bySession: [String: SessionAttention] = [:] {
        didSet {
            // Covers dismiss/reply, a new turn, and removals discovered by history reload.
            for (id, old) in oldValue where bySession[id]?.id != old.id {
                MainActor.assumeIsolated { notificationWatcher.resolve(sessionID: id, id: old.id) }
            }
        }
    }
    /// Monotonic generation bumped on live `receive` / `dismiss` so an overlapping
    /// `reloadHistory` merges instead of clobbering newer state.
    private(set) var generation: UInt64 = 0
    /// Event IDs dismissed in memory (by session ID) so an overlapping disk scan cannot resurrect them.
    private var dismissedIDs: [String: String] = [:]
    /// Timestamps of recent live kqueue attention arrivals (guards against polling-lag wipes).
    private var liveReceivedAt: [String: Date] = [:]

    func event(for sessionID: String?) -> SessionAttention? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return bySession[sessionID]
    }

    /// The question the session is waiting on, if that is what it wants.
    func question(for sessionID: String?) -> SessionAttention? {
        event(for: sessionID).flatMap { $0.kind == "question" ? $0 : nil }
    }

    func showTraffic(_ event: SessionTraffic) {
        let cues = event.cues(now: Date())
        guard let expires = cues.values.first?.expires else { return }
        trafficCues.merge(cues) { old, new in old.expires > new.expires ? old : new }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expires.timeIntervalSinceNow)) { [weak self] in
            guard let self else { return }
            // A newer exchange may have reused either endpoint.
            self.trafficCues = self.trafficCues.filter { $0.value.expires > expires }
        }
    }

    func resolveAlerts(sessionID: String, kinds: Set<String>) {
        MainActor.assumeIsolated {
            for event in notificationWatcher.history where event.sessionID == sessionID && kinds.contains(event.kind)
                && !notificationWatcher.resolvedIDs.contains(event.id) {
                notificationWatcher.resolve(sessionID: sessionID, id: event.id)
            }
        }
    }

    /// Alert that a session wants input, failed or finished, unless the user is looking at it
    /// or it asked for attention itself.
    func announceTransition(sessionID: String, title: String, workspace: String, kind: String) -> Bool {
        guard !sessionID.isEmpty, notificationWatcher.isViewingSession?(sessionID) != true,
              bySession[sessionID] == nil,
              !receivedRecently(sessionID, now: Date()),
              // The host writes attention.json before the watcher sees the explicit request.
              SessionAttention.load(sessionID: sessionID) == nil else { return false }
        let message: String
        switch kind {
        case "approval": message = "Waiting for your input."
        case "failed": message = "The turn failed."
        default: message = "The turn finished."
        }
        let event = SessionAttention(
            id: UUID().uuidString, sessionID: sessionID, kind: kind, message: message,
            workspace: workspace, title: title,
            createdAt: ISO8601DateFormatter().string(from: Date()))
        MainActor.assumeIsolated { notificationWatcher.deliver(event) }
        return true
    }

    @MainActor
    func receive(_ event: SessionAttention) {
        guard !event.sessionID.isEmpty else { return }
        if event.kind == "info" { liveReceivedAt[event.sessionID] = Date() }
        if event.isPersistentAttention {
            generation &+= 1
            dismissedIDs.removeValue(forKey: event.sessionID)
            liveReceivedAt[event.sessionID] = Date()
            if bySession[event.sessionID] != event {
                bySession[event.sessionID] = event
            }
        }
    }

    @MainActor
    func dismiss(_ sessionID: String) {
        guard !sessionID.isEmpty else { return }
        generation &+= 1
        if let existing = bySession.removeValue(forKey: sessionID), !existing.id.isEmpty {
            dismissedIDs[sessionID] = existing.id
        }
        liveReceivedAt.removeValue(forKey: sessionID)
        // Single local unlink; deleting synchronously avoids racing an overlapping reloadHistory.
        if let dismissed = dismissedIDs[sessionID],
           SessionAttention.load(sessionID: sessionID)?.id == dismissed {
            _ = SessionAttention.clear(sessionID: sessionID)
        }
    }

    /// The live browser is the agent's again. pcode removes the file as well, unseen from here.
    @MainActor
    func handedBack(_ sessionID: String) {
        if bySession[sessionID]?.kind == SessionAttention.handover { dismiss(sessionID) }
    }

    /// A new turn answers whatever the session last asked for, unless that arrived moments ago:
    /// a fast mid-turn `notify_user` can get here ahead of the host poll.
    func turnStarted(_ sessionID: String, now: Date) {
        guard let current = bySession[sessionID], !receivedRecently(sessionID, now: now) else { return }
        guard ["question", SessionAttention.handover].contains(current.kind) else { return settled(current) }
        // A finished job or a scheduled prompt starts turns too, and answers nothing. pcode
        // removes the file when a message does, moments after the host starts working.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard SessionAttention.load(sessionID: sessionID)?.id != current.id else { return }
            self?.settled(current)
        }
    }

    private func settled(_ event: SessionAttention) {
        guard bySession[event.sessionID]?.id == event.id else { return }
        generation &+= 1
        bySession.removeValue(forKey: event.sessionID)
    }

    /// Take the flags a history reload read from disk, which it began at `scanGeneration`.
    func merge(disk: [String: SessionAttention], scanGeneration: UInt64) {
        var merged = disk.filter { sid, attn in
            dismissedIDs[sid] != attn.id
        }
        if scanGeneration != generation {
            // Preserve any live kqueue notifications received while reloadHistory was scanning.
            for (sid, liveAttn) in bySession {
                if dismissedIDs[sid] != liveAttn.id {
                    merged[sid] = liveAttn
                }
            }
        }
        // Drop dismissed IDs once disk no longer reports them.
        for (sid, dismissedID) in dismissedIDs where disk[sid]?.id != dismissedID {
            dismissedIDs.removeValue(forKey: sid)
        }
        if merged != bySession { bySession = merged }
    }

    private func receivedRecently(_ sessionID: String, now: Date) -> Bool {
        now.timeIntervalSince(liveReceivedAt[sessionID] ?? .distantPast) <= 2.5
    }
}
