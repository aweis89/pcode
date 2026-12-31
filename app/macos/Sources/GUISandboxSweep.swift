import ApplicationServices
import Foundation

/// One look at a session's apps: ask new ones for their accessibility tree, and put windows
/// that aren't on the virtual display onto it. Every question waits for the app's answer, so it
/// runs off the main thread: an app that is stuck, or stopped in a debugger, would hold up the
/// user's typing in Pcode.
struct GUISandboxSweep {
    let pids: [pid_t]
    /// Those of `pids` to ask for their tree.
    let unasked: Set<pid_t>
    let deviceHub: DeviceHubWindow?
    /// Nil while the user has the apps: their windows stay where they are.
    let display: CGRect?
    /// Other sessions' windows.
    let taken: [CGRect]

    struct Report {
        /// The apps that kept the question waiting until it timed out.
        var stuck: Set<pid_t> = []
        /// Those of `unasked` that needn't be asked again.
        var asked: Set<pid_t> = []
        /// Device Hub's window is closed or shows something else.
        var lostDeviceHub = false
        /// How many windows each app has open.
        var windows: [pid_t: Int] = [:]
        /// The ones that weren't on the display.
        var moved: [AXElement] = []
    }

    private static let queue = DispatchQueue(label: "pcode.gui-sandbox.sweep", qos: .userInitiated, attributes: .concurrent)

    static func runInBackground(_ sweep: GUISandboxSweep) async -> Report {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: sweep.run()) }
        }
    }

    private func run() -> Report {
        var report = Report()
        guard AXIsProcessTrusted() else { return report }
        var windows: [AXElement] = []
        for pid in pids {
            let app = AXElement.application(pid), start = ContinuousClock.now
            guard app.isAlive else {
                // One that is only starting refuses at once, and is worth asking again soon.
                if start.duration(to: .now) > .milliseconds(200) { report.stuck.insert(pid) }
                continue
            }
            if unasked.contains(pid), app.askForTree() { report.asked.insert(pid) }
            let own: [AXElement]
            if let deviceHub, deviceHub.pid == pid {
                report.lostDeviceHub = deviceHub.isLost
                own = [deviceHub.window].compactMap { $0 }
            } else {
                own = app.windows
            }
            report.windows[pid] = own.count
            windows += own
        }
        if let display { report.moved = GUIWindowMover.gather(windows, onto: display, taken: taken) }
        return report
    }
}

/// Which apps the sweep leaves alone for now: one that doesn't answer is asked again after 2
/// seconds, then 4, then every 8.
struct GUISandboxBackoff {
    static let first: Duration = .seconds(2)
    static let longest: Duration = .seconds(8)

    private var waits: [pid_t: (length: Duration, until: ContinuousClock.Instant)] = [:]

    func isDue(_ pid: pid_t, at now: ContinuousClock.Instant = .now) -> Bool {
        waits[pid].map { $0.until <= now } ?? true
    }

    /// `pids` were asked, and `stuck` of them didn't answer.
    mutating func record(_ pids: [pid_t], stuck: Set<pid_t>, at now: ContinuousClock.Instant = .now) {
        for pid in pids {
            guard stuck.contains(pid) else { waits[pid] = nil; continue }
            // A launch asks without waiting its turn; that mustn't lengthen the wait.
            guard isDue(pid, at: now) else { continue }
            let length = waits[pid].map { min($0.length * 2, Self.longest) } ?? Self.first
            waits[pid] = (length, now + length)
        }
    }

    /// Forget apps that quit: a number may be another process's later.
    mutating func keep(only pids: [pid_t]) {
        waits = waits.filter { pids.contains($0.key) }
    }
}
