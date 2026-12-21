import Foundation

/// A session's live turn status and send mode, as the composer strip shows it.
struct PCodeComposerStatus: Equatable {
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

    func withPhase(_ phase: String) -> PCodeComposerStatus {
        PCodeComposerStatus(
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
}
