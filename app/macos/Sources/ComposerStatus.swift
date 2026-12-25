import Foundation

/// A session's live turn status and send mode, as the composer strip shows it.
struct ComposerStatus: Equatable {
    let busy: Bool
    let phase: String
    let sendMode: String
    let sendModeOnce: Bool
    let starting: Bool
    let steeringPending: Int
    let queued: Int
    let jobs: Int
    let btwRunning: Int
    let btwReady: Int
    let cacheNote: String
    /// The composer holds unsent text.
    var draft: Bool? = nil

    var hasDraft: Bool { draft == true }

    /// The one sign of pcode starting a native pane shows: a sent message's phase while
    /// it waits for the session to come up.
    static let startupPhase = "Starting"

    /// Height of the native status strips above the composer and closed-session tray.
    static let stripHeight: CGFloat = 22

    func withPhase(_ phase: String) -> ComposerStatus {
        ComposerStatus(
            busy: busy,
            phase: phase,
            sendMode: sendMode,
            sendModeOnce: sendModeOnce,
            starting: starting,
            steeringPending: steeringPending,
            queued: queued,
            jobs: jobs,
            btwRunning: btwRunning,
            btwReady: btwReady,
            cacheNote: cacheNote,
            draft: draft
        )
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        let rem = total % 60
        return rem == 0 ? "\(minutes)m" : "\(minutes)m \(rem)s"
    }

    /// A ticking clock: `8s`, `4m 05s`, `1h 04m`. Padded, so the text after it stays put
    /// from one second to the next.
    static func liveClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return String(format: "%dm %02ds", total / 60, total % 60) }
        return String(format: "%dh %02dm", total / 3600, total % 3600 / 60)
    }

    /// How long a phase lasts before the live line names it. Shorter ones change too often
    /// to read.
    static let longPhaseSeconds: TimeInterval = 10

    /// `· Thinking 45s`, for a wait with nothing else on screen to explain it. Running tools
    /// have rows with clocks of their own, and an answer being written shows itself.
    static func longPhaseLabel(_ phase: String, lasting seconds: TimeInterval) -> String? {
        guard seconds >= longPhaseSeconds, !phase.isEmpty else { return nil }
        switch ActivityState.classify(phase) {
        case .responding: return nil
        case .executing where !ActivityState.isDelegating(phase): return nil
        default: return "· \(phase) \(liveClock(seconds))"
        }
    }
}
