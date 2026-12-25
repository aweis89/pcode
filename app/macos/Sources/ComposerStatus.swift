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

    /// The clock beside a phase's name, once it has lasted long enough to be worth one.
    static func phaseClock(_ seconds: TimeInterval) -> String? {
        seconds >= 10 ? liveClock(seconds) : nil
    }
}

/// When the running turn's prompt started: the host's own time, or when this app first saw
/// the turn if the host has not said (starting up, or an older pcode).
struct TurnClock {
    private(set) var startedAt: Date?
    private var promptWasRunning = false

    mutating func update(active: Bool, state: HostClientState, at now: Date) {
        let promptRunning = state.promptState == "running"
        // A queued prompt starts without the session going idle in between.
        if promptRunning && !promptWasRunning { startedAt = nil }
        promptWasRunning = promptRunning
        // The live line is hidden during MCP work alone, so that time is not the next prompt's.
        guard active, !state.isOnlyMCPWork else { return startedAt = nil }
        startedAt = (promptRunning ? state.promptStarted : nil) ?? startedAt ?? now
    }
}
