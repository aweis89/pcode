import AppKit
import ApplicationServices

/// The GUI Sandbox: agents launch dev apps onto Pcode's virtual display and drive them
/// there, without touching the user's screens. Protocol: `dev/gui-sandbox.md`.
///
/// Off until the user turns it on (Settings > Agents), and each session asks once in its
/// composer before its first launch. Every action is scoped to the asking session's own
/// apps (`PCodeGUISandboxSession`); the virtual display exists only while some session
/// has apps on it.
@MainActor
final class PCodeGUISandbox: ObservableObject {
    static let shared = PCodeGUISandbox()

    static let enabledKey = "guiSandbox.enabled"
    static let simulatorKey = "guiSandbox.allowSimulator"

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Self.enabledKey)
            if !enabled { closeAll() }
        }
    }

    @Published var allowSimulator: Bool {
        didSet { defaults.set(allowSimulator, forKey: Self.simulatorKey) }
    }

    @Published private(set) var sessions: [String: PCodeGUISandboxSession] = [:]
    let preview = PCodeVirtualDisplayPreview()
    let display: PCodeVirtualDisplay
    private let defaults: UserDefaults
    private var sweep: Timer?

    init(display: PCodeVirtualDisplay = .shared, defaults: UserDefaults = .standard) {
        self.display = display
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
        allowSimulator = defaults.bool(forKey: Self.simulatorKey)
        display.addRescuer("gui-sandbox") { [weak self] _ in
            MainActor.assumeIsolated { self?.rescueAll() }
        }
    }

    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Show the system's Accessibility prompt (and list Pcode in its pane).
    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func session(_ id: String, directory: String) -> PCodeGUISandboxSession {
        if let existing = sessions[id] {
            existing.directory = directory
            return existing
        }
        let made = PCodeGUISandboxSession(id: id, directory: directory)
        sessions[id] = made
        return made
    }

    var activeSessions: [PCodeGUISandboxSession] {
        sessions.values.filter { !$0.apps.isEmpty }.sorted { $0.id < $1.id }
    }

    // MARK: Session lifecycle

    /// The session closed: quit what it launched (rescuing anything that won't quit),
    /// and give up the display if nobody else is on it.
    func endSession(_ id: String) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        let pids = session.runningPIDs()
        rescue(pids)
        for pid in session.apps.map(\.pid) where !session.isSimulator(pid) { terminate(pid, session: session) }
        display.release(session.holderKey)
        updateSweep()
    }

    func closeAll() {
        for id in Array(sessions.keys) { endSession(id) }
    }

    /// Bring every sandboxed window to the main display (the manual "Rescue Windows").
    func rescueAll() {
        for session in sessions.values { rescue(session.runningPIDs()) }
    }

    /// The user takes `session`'s apps back: windows to the main display, agent paused.
    func takeOver(_ session: PCodeGUISandboxSession) {
        session.takenOver = true
        session.paused = true
        rescue(session.runningPIDs())
        if let pid = session.apps.last?.pid { NSRunningApplication(processIdentifier: pid)?.activate() }
    }

    /// Hand the apps back to the agent: onto the display again, unpaused.
    func handBack(_ session: PCodeGUISandboxSession) {
        session.takenOver = false
        session.paused = false
        if let bounds = display.bounds { PCodeGUIWindowMover.gather(session.runningPIDs(), onto: bounds) }
    }

    private func rescue(_ pids: [pid_t]) {
        guard !pids.isEmpty, Self.hasAccessibility else { return }
        PCodeGUIWindowMover.rescue(pids, from: display.bounds)
    }

    private func terminate(_ pid: pid_t, session: PCodeGUISandboxSession) {
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            if !app.terminate() { app.forceTerminate() }
        } else if let process = session.processes[pid], process.isRunning {
            process.terminate()
        }
        session.forget(pid)
    }

    /// Every second while apps are on the display: catch new windows (the agent's apps
    /// open them whenever they like) and drop apps that quit.
    private func updateSweep() {
        let needed = !activeSessions.isEmpty
        if needed, sweep == nil {
            sweep = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sweepOnce() }
            }
        } else if !needed {
            sweep?.invalidate()
            sweep = nil
        }
    }

    private func sweepOnce() {
        for session in sessions.values {
            if session.pruneExited(), session.apps.isEmpty { display.release(session.holderKey) }
            guard !session.takenOver, let bounds = display.bounds, Self.hasAccessibility else { continue }
            PCodeGUIWindowMover.gather(session.runningPIDs(), onto: bounds)
        }
        updateSweep()
    }

    // MARK: Actions

    /// One `gui_action` from `session`'s host. Always completes with a reply dict.
    func perform(
        _ action: String, params: [String: Any], session: PCodeGUISandboxSession
    ) async -> [String: Any] {
        if action == "status" { return status(session) }
        if let refusal = await gate(action, session: session) { return refusal }
        switch action {
        case "launch": return await launch(params, session: session)
        case "close": return close(params, session: session)
        default: break
        }
        if session.paused {
            return Self.failure(.paused, session.takenOver
                ? "The user took the app over and is using it themselves."
                : "The user paused the agent's GUI control.")
        }
        session.pruneExited()
        guard !session.apps.isEmpty else {
            return Self.failure(.noApp, "Nothing is running in this session's GUI Sandbox.")
        }
        guard let id = display.displayID, let bounds = display.bounds else {
            return Self.failure(.noDisplay, "The virtual display is gone; launch the app again.")
        }
        let target = PCodeGUIActionTarget(session: session, displayID: id, bounds: bounds)
        switch action {
        case "screenshot": return await target.screenshot()
        case "tree": return target.tree(params)
        case "click": return target.click(params)
        case "type": return target.type(params)
        case "press": return target.press(params)
        case "scroll": return target.scroll(params)
        default: return Self.failure(.badArgs, "Unknown GUI Sandbox action \"\(action)\".")
        }
    }

    func status(_ session: PCodeGUISandboxSession) -> [String: Any] {
        session.pruneExited()
        return [
            "ok": true,
            "enabled": enabled,
            "accessibility": Self.hasAccessibility,
            "screen_recording": PCodeVirtualDisplayCapture.hasScreenRecording,
            "display_active": display.isActive,
            "simulator_allowed": allowSimulator,
            "apps": session.apps.map { ["pid": Int($0.pid), "name": $0.name] },
        ]
    }

    /// Settings, per-session approval and permissions, in the order the user fixes them.
    private func gate(_ action: String, session: PCodeGUISandboxSession) async -> [String: Any]? {
        guard enabled else {
            return Self.failure(.disabled, "The GUI Sandbox is off in Pcode.app.")
        }
        if action == "close" { return nil }
        switch session.activation {
        case .declined:
            return Self.failure(.declined, "The user declined the GUI Sandbox for this session.")
        case .granted:
            break
        case .unasked, .asking:
            guard await askActivation(session) else {
                return Self.failure(.declined, "The user declined the GUI Sandbox for this session.")
            }
        }
        if !Self.hasAccessibility {
            return Self.permissionFailure("accessibility")
        }
        if action == "screenshot", !PCodeVirtualDisplayCapture.hasScreenRecording {
            return Self.permissionFailure("screen_recording")
        }
        return nil
    }

    private func askActivation(_ session: PCodeGUISandboxSession) async -> Bool {
        guard let request = session.requestActivation else {
            session.activation = .granted
            return true
        }
        session.activation = .asking
        let granted = await withCheckedContinuation { continuation in
            request { continuation.resume(returning: $0) }
        }
        session.activation = granted ? .granted : .declined
        return granted
    }

    private func close(_ params: [String: Any], session: PCodeGUISandboxSession) -> [String: Any] {
        session.pruneExited()
        var pids = session.apps.map(\.pid)
        if let raw = params["pid"] {
            guard let pid = (raw as? NSNumber).map({ pid_t($0.int32Value) }), pids.contains(pid) else {
                return Self.failure(.notAllowed, "PID \(raw) isn't an app this session launched.")
            }
            pids = [pid]
        }
        guard !pids.isEmpty else {
            return ["ok": true, "closed": [Int](), "message": "Nothing to close."]
        }
        rescue(pids.filter(session.isSimulator))
        for pid in pids {
            if session.isSimulator(pid) { session.forget(pid) } else { terminate(pid, session: session) }
        }
        if session.apps.isEmpty { display.release(session.holderKey) }
        updateSweep()
        return ["ok": true, "closed": pids.map(Int.init), "message": "Closed \(pids.count) app(s)."]
    }

    private func launch(_ params: [String: Any], session: PCodeGUISandboxSession) async -> [String: Any] {
        let target = (params["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let args = (params["args"] as? [Any])?.compactMap { $0 as? String } ?? []
        guard !target.isEmpty else { return Self.failure(.badArgs, "Give an app path, executable or bundle id.") }
        let resolved: PCodeGUILauncher.Target
        switch PCodeGUILauncher.resolve(target, directory: session.directory, allowSimulator: allowSimulator) {
        case .failure(let failure): return failure.reply
        case .success(let value): resolved = value
        }
        switch display.acquire(session.holderKey) {
        case .failure(let error): return Self.failure(.noDisplay, error.description)
        case .success: break
        }
        _ = display.waitForScreen(timeout: 2)
        let launched: PCodeGUILauncher.Launched
        do {
            launched = try await PCodeGUILauncher.launch(resolved, args: args, directory: session.directory)
        } catch {
            if session.apps.isEmpty { display.release(session.holderKey) }
            return Self.failure(.launchFailed, "\(target) did not start: \(error.localizedDescription)")
        }
        session.admit(launched.pid, name: launched.name, simulator: resolved.isSimulator)
        if let process = launched.process { session.processes[launched.pid] = process }
        session.takenOver = false
        updateSweep()
        // Give the app a moment to open its first window, then put it on the display.
        var windows = 0
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            guard let bounds = display.bounds else { break }
            windows = PCodeGUIWindowMover.gather(session.runningPIDs(), onto: bounds)
            if windows > 0 { break }
        }
        let note = windows > 0 ? "\(windows) window(s) on the GUI Sandbox" : "no window yet; it is moved there when one opens"
        return [
            "ok": true, "pid": Int(launched.pid), "name": launched.name, "windows": windows,
            "message": "Launched \(launched.name) (pid \(launched.pid)); \(note).",
        ]
    }

    // MARK: Replies

    enum Code: String {
        case disabled, declined, permission, paused
        case notAllowed = "not_allowed", staleRef = "stale_ref", secureField = "secure_field"
        case noDisplay = "no_display", noApp = "no_app", badArgs = "bad_args", launchFailed = "launch_failed"
    }

    static func failure(_ code: Code, _ error: String) -> [String: Any] {
        ["ok": false, "code": code.rawValue, "error": error]
    }

    static func permissionFailure(_ which: String) -> [String: Any] {
        let name = which == "accessibility" ? "Accessibility" : "Screen Recording"
        var reply = failure(.permission, "Pcode.app lacks the \(name) permission.")
        reply["permission"] = which
        return reply
    }
}
