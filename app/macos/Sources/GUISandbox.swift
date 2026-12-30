import AppKit
import ApplicationServices
import Combine

/// The GUI Sandbox: agents launch dev apps onto Pcode's virtual display and drive them
/// there, without touching the user's screens. Protocol: `dev/gui-sandbox.md`.
///
/// By default each session asks once in its composer before its first launch; Settings >
/// Agents can allow it without asking, or turn it off (`Access`). Every action is scoped
/// to the asking session's own apps (`GUISandboxSession`); the virtual display exists
/// only while some session has apps on it.
@MainActor
final class GUISandbox: ObservableObject {
    static let shared = GUISandbox()

    /// Who may use the sandbox: the one setting behind it.
    enum Access: String, CaseIterable, Identifiable {
        case ask, allow, off

        var id: String { rawValue }

        var label: String {
            switch self {
            case .ask: "Ask Each Session"
            case .allow: "Allow Without Asking"
            case .off: "Off"
            }
        }
    }

    static let accessKey = "guiSandbox.access"
    /// The on/off toggle `access` replaced; read only until a choice is saved.
    static let legacyEnabledKey = "guiSandbox.enabled"
    static let simulatorKey = "guiSandbox.allowSimulator"

    @Published var access: Access {
        didSet {
            defaults.set(access.rawValue, forKey: Self.accessKey)
            switch access {
            case .ask: break
            case .allow: settlePrompts(true)
            case .off: turnOff()
            }
        }
    }

    var enabled: Bool { access != .off }

    @Published var allowSimulator: Bool {
        didSet {
            defaults.set(allowSimulator, forKey: Self.simulatorKey)
            if !allowSimulator { revokeSimulator() }
        }
    }

    @Published private(set) var sessions: [String: GUISandboxSession] = [:]
    /// Recordings that turning the sandbox off ended, for each session to still collect.
    private var uncollected: [String: GUIRecorder] = [:]
    let display: VirtualDisplay
    private let defaults: UserDefaults
    private var sweep: Timer?
    private var terminateObserver: NSObjectProtocol?

    init(display: VirtualDisplay = .shared, defaults: UserDefaults = .standard) {
        self.display = display
        self.defaults = defaults
        access = Self.savedAccess(defaults)
        allowSimulator = defaults.bool(forKey: Self.simulatorKey)
        display.addRescuer("gui-sandbox") { [weak self] _ in
            MainActor.assumeIsolated { self?.rescueAll() }
        }
        // Quitting Pcode quits what agents launched, as closing their sessions would.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeAll() }
        }
    }

    /// Only an explicit "off" from the old toggle carries over: having it on still meant asking.
    static func savedAccess(_ defaults: UserDefaults) -> Access {
        if let saved = defaults.string(forKey: accessKey).flatMap(Access.init) { return saved }
        return defaults.object(forKey: legacyEnabledKey) as? Bool == false ? .off : .ask
    }

    /// The setting changed under prompts still showing: answer them and take them down.
    private func settlePrompts(_ answer: Bool?) {
        for session in sessions.values where session.activation == .asking { session.settlePrompt?(answer) }
    }

    /// Whether `session` is still the live one for its pane, with the sandbox on: an
    /// action that awaited (a launch, the approval prompt) re-checks before acting.
    func isLive(_ session: GUISandboxSession) -> Bool {
        enabled && sessions[session.id] === session
    }

    /// Simulator was turned off: no session keeps it.
    private func revokeSimulator() {
        for session in sessions.values {
            guard let pid = session.allowlist.simulator else { continue }
            letGo(ofSimulator: pid, session: session)
            releaseIfUnused(session)
        }
        updateSweep()
    }

    /// Simulator and Device Hub are shared: never quit (Device Hub would shut down every
    /// booted simulator), and left where they are while another session has the same window.
    func letGo(ofSimulator pid: pid_t, session: GUISandboxSession) {
        let window = session.deviceHub, users = session.takenOver
        let windows = session.windows(of: [pid])
        // Forgetting ends a recording, which must happen before its window moves away.
        session.forget(pid)
        if let other = sessions.values.first(where: { $0 !== session && $0.isSimulator(pid) && $0.deviceHub?.id == window?.id }) {
            // Closing a window the sandbox opened is now up to whoever still has it.
            if let window, window.opened { other.deviceHub = window }
            return
        }
        if let window, window.opened, !users { window.close() } else { rescue(windows) }
    }

    /// Give `session` the window opened for it, unless the user took over, the session closed
    /// or the setting went off while it opened. Then only what the launch added is undone:
    /// the user may be in the window the session had.
    func adopt(_ new: DeviceHubWindow, session: GUISandboxSession) -> Bool {
        guard isLive(session), !session.paused, allowSimulator else {
            if new.opened, !sessions.values.contains(where: { $0.deviceHub?.id == new.id }) { new.close() }
            return false
        }
        let old = session.deviceHub
        // One simulator at a time.
        if let old, old.id != new.id { letGo(ofSimulator: old.pid, session: session) }
        // Launched again, it is still a window the sandbox opened.
        session.deviceHub = old?.id == new.id && old?.opened == true ? new.with(opened: true) : new
        return true
    }

    static var hasAccessibility: Bool { GUISandboxPermission.accessibility.isGranted }
    /// Whether Pcode may control at least one app; calls to any other just fail.
    static var controlsAnyApp: Bool { AXIsProcessTrusted() }

    /// Replaced in tests, which must neither depend on this Mac's grants nor open System Settings.
    var isGranted: (GUISandboxPermission) -> Bool = { $0.isGranted }
    var isLimitedToChosenApps: (GUISandboxPermission) -> Bool = { $0.isLimitedToChosenApps }
    var openSettings: (GUISandboxPermission) -> Void = { $0.openSettings() }
    /// Behind the lock screen a launch still opens a window and a posted key reports no error,
    /// but keys and clicks are dropped, a screenshot fails and an app's only element is itself.
    var isLocked: () -> Bool = {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
    /// How long an action waits for the user to finish in System Settings.
    var grantTimeout: Duration = .seconds(180)
    var grantPoll: Duration = .milliseconds(500)

    func session(_ id: String, directory: String) -> GUISandboxSession {
        if let existing = sessions[id] {
            existing.directory = directory
            return existing
        }
        let made = GUISandboxSession(id: id, directory: directory)
        made.recorder = uncollected.removeValue(forKey: id)
        sessions[id] = made
        return made
    }

    /// Who has apps open for coding session `id`, now and as it changes; nil while none are.
    func use(by id: String) -> AnyPublisher<GUISandboxUse?, Never> {
        $sessions.map { $0[id] }
            .removeDuplicates { $0 === $1 }
            .map { session -> AnyPublisher<GUISandboxUse?, Never> in
                guard let session else { return Just(nil).eraseToAnyPublisher() }
                return session.$apps.combineLatest(session.$paused)
                    .map { GUISandboxUse(apps: $0.map(\.name), isUsers: $1) }.eraseToAnyPublisher()
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var activeSessions: [GUISandboxSession] {
        sessions.values.filter { !$0.apps.isEmpty }.sorted { $0.id < $1.id }
    }

    // MARK: Session lifecycle

    /// The session closed: quit what it launched (rescuing anything that won't quit),
    /// and give up the display if nobody else is on it.
    func endSession(_ id: String) {
        uncollected[id] = nil
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.onUserControl = nil  // Its apps closing is not the user's doing.
        session.recorder?.finish()
        // Anything still waiting on the approval prompt gets no answer.
        let waiters = session.activationWaiters
        session.activationWaiters.removeAll()
        session.activation = .unasked
        for waiter in waiters { waiter.resume(returning: nil) }
        // Drop exited roots first: a reused PID must never be terminated.
        session.pruneExited()
        if let pid = session.allowlist.simulator { letGo(ofSimulator: pid, session: session) }
        rescue(session.windows())
        for pid in session.apps.map(\.pid) { quit(pid, session: session) }
        display.release(session.holderKey)
        updateSweep()
    }

    func closeAll() {
        for id in Array(sessions.keys) { endSession(id) }
    }

    /// The setting went off. The coding sessions live on, so what they recorded is kept.
    private func turnOff() {
        settlePrompts(nil)
        let recorders = sessions.compactMapValues(\.recorder)
        for recorder in recorders.values { recorder.finish(note: "The GUI Sandbox was turned off.") }
        closeAll()
        uncollected.merge(recorders) { _, new in new }
    }

    /// Bring every sandboxed window to the main display (the manual "Rescue Windows").
    func rescueAll() {
        for session in sessions.values { rescue(session.windows()) }
    }

    /// The user takes `session`'s apps back: windows to the main display, agent paused.
    func takeOver(_ session: GUISandboxSession) {
        session.takenOver = true
        session.paused = true
        rescue(session.windows())
        if let pid = session.apps.last?.pid { NSRunningApplication(processIdentifier: pid)?.activate() }
    }

    /// Hand the apps back to the agent: onto the display again, unpaused.
    func handBack(_ session: GUISandboxSession) {
        session.takenOver = false
        session.paused = false
        if let bounds = display.bounds { GUIWindowMover.gather(session.windows(), onto: bounds, taken: othersWindows(than: session)) }
    }

    private func rescue(_ windows: [AXElement]) {
        guard !windows.isEmpty, Self.controlsAnyApp else { return }
        GUIWindowMover.rescue(windows, from: display.bounds)
    }

    /// Quit a root the session launched and the apps it started (Electron under
    /// `npm start`), which would otherwise outlive it, reparented out of the allowlist.
    private func quit(_ root: pid_t, session: GUISandboxSession) {
        var tree = GUIAllowlist()
        tree.admit(root)
        let children = session.runningPIDs().filter { $0 != root && tree.allows($0) }
        for pid in children + [root] {
            if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
                if !app.terminate() { app.forceTerminate() }
            } else if pid == root, let process = session.processes[pid], process.isRunning {
                process.terminate()
            }
        }
        session.forget(root)
    }

    /// Every second while apps are on the display: catch new windows (the agent's apps
    /// open them whenever they like) and drop apps that quit.
    private func updateSweep() {
        let needed = sessions.values.contains { !$0.apps.isEmpty }
        if needed, sweep == nil {
            sweep = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sweepOnce() }
            }
        } else if !needed {
            sweep?.invalidate()
            sweep = nil
        }
    }

    /// Whichever path notices the last exit must give up the display. If a status
    /// request prunes it first, the next sweep won't see a change and stops its timer.
    private func pruneExited(_ session: GUISandboxSession, askingApps: Bool = true) {
        if session.pruneExited(askingApps: askingApps), session.apps.isEmpty {
            releaseIfUnused(session)
            updateSweep()
        }
    }

    private func releaseIfUnused(_ session: GUISandboxSession) {
        if session.apps.isEmpty, session.pendingLaunches == 0 { display.release(session.holderKey) }
    }

    private func othersWindows(than session: GUISandboxSession) -> [CGRect] {
        sessions.values.filter { $0 !== session && !$0.apps.isEmpty }.flatMap { $0.onScreenWindows().map(\.frame) }
    }

    func sweepOnce() {
        for session in sessions.values where !session.apps.isEmpty {
            pruneExited(session, askingApps: false)
            guard !session.apps.isEmpty, !session.isSweeping else { continue }
            session.isSweeping = true
            Task {
                await gather(session)
                session.isSweeping = false
            }
        }
        updateSweep()
    }

    /// Asks the apps, off the main thread. Replaced in tests.
    var runSweep: (GUISandboxSweep) async -> GUISandboxSweep.Report = GUISandboxSweep.runInBackground

    /// Put `session`'s windows on the display, unless the user has them. Returns how many it has.
    /// Without `all`, apps that haven't been answering are left out until their wait is over.
    @discardableResult
    private func gather(_ session: GUISandboxSession, all: Bool = false) async -> Int {
        guard let bounds = display.bounds else { return 0 }
        let sweep = session.nextSweep(onto: session.takenOver ? nil : bounds, taken: othersWindows(than: session), all: all)
        let report = await runSweep(sweep)
        session.record(report, of: sweep)
        // Meanwhile the user may have taken the apps back, or the session let go of them.
        GUIWindowMover.rescue(strays(among: report.moved, display: bounds), from: bounds)
        guard isLive(session) else { return 0 }
        if report.lostDeviceHub, let hub = sweep.deviceHub, session.deviceHub?.id == hub.id {
            session.forget(hub.pid)
            releaseIfUnused(session)
            updateSweep()
        }
        if !session.takenOver {
            session.recorder?.follow(session.captureScope(), windows: session.onScreenWindows().map(\.frame))
        }
        return report.windows
    }

    /// Those of `windows`, just moved to `bounds`, that no longer belong there.
    func strays(among windows: [AXElement], display bounds: CGRect) -> [AXElement] {
        windows.filter { window in
            display.bounds != bounds || !sessions.values.contains { session in
                guard !session.takenOver, session.allows(window.pid) else { return false }
                // Sessions share Device Hub, each with a window of its own.
                guard let hub = session.deviceHub, hub.pid == window.pid else { return true }
                return window.windowID == hub.id
            }
        }
    }

    // MARK: Actions

    /// One `gui_action` from `session`'s host. Always completes with a reply dict.
    func perform(
        _ action: String, params: [String: Any], session: GUISandboxSession
    ) async -> [String: Any] {
        if action == "status" { return status(session) }
        // Collecting a recording always works, whatever ended it: a pause, the app quitting,
        // a permission taken away or the sandbox turned off.
        if action == "record", params["on"] as? Bool == false { return await stopRecording(session) }
        if let refusal = await gate(action, session: session) { return refusal }
        if action == "close" {
            pruneExited(session)
            // Quitting an app under the user's hands would lose what they are doing in it.
            if let refusal = Self.inUse(session) { return refusal }
            return await closeSaving(params, session: session)
        }
        if isLocked() {
            return Self.failure(.locked, "The Mac is locked, and macOS lets nothing see or use its apps until it is unlocked. Nothing was done.")
        }
        // The user is clicking or typing in the app: act once they stop, as the live browser does.
        for _ in 0..<200 where session.userDriving && !session.paused { try? await Task.sleep(for: .milliseconds(100)) }
        guard isLive(session) else { return Self.failure(.disabled, "The session closed or the GUI Sandbox was turned off.") }
        if session.userDriving, !session.paused {
            return Self.failure(.paused, "The user is using the app right now; try again in a moment.")
        }
        if session.paused {
            return Self.failure(.paused, session.takenOver
                ? "The user took the app over and is using it themselves."
                : "The user has taken the app over.")
        }
        // Meant for what was there before they used it.
        if session.needsLook, Self.inputs.contains(action) {
            return Self.failure(.paused, "The user has used the app since you last looked at it.")
        }
        session.agentActed()
        if action == "launch" { return await launch(params, session: session) }
        pruneExited(session)
        guard !session.apps.isEmpty else {
            return Self.failure(.noApp, "Nothing is running in this session's GUI Sandbox.")
        }
        guard let id = display.displayID, let bounds = display.bounds else {
            return Self.failure(.noDisplay, "The virtual display is gone; launch the app again.")
        }
        let target = GUIActionTarget(session: session, displayID: id, bounds: bounds, posts: isGranted(.accessibility))
        let looks = ["screenshot", "tree"].contains(action), neededLook = session.needsLook
        // Before looking: what the user does meanwhile may not be in it.
        if looks { session.needsLook = false }
        let reply = await run(action, params, target: target)
        if looks, neededLook, reply["ok"] as? Bool != true { session.needsLook = true }
        // Only this action needs to post events. Once that's allowed, start over: anything
        // may have changed while the user was in System Settings.
        if !target.posts, reply["needs_input"] as? Bool == true, await askPermission(.accessibility, session: session) {
            return await perform(action, params: params, session: session)
        }
        return reply
    }

    /// What acts on the apps as the agent last saw them. Python's `_INPUT` is the same list.
    static let inputs: Set<String> = ["click", "perform", "type", "paste", "press", "scroll"]

    private func run(_ action: String, _ params: [String: Any], target: GUIActionTarget) async -> [String: Any] {
        switch action {
        case "screenshot": return await target.screenshot(closeUp: params["close_up"] as? Bool == true)
        case "record": return await startRecording(
            target.session, displayID: target.displayID, isSmooth: params["smooth"] as? Bool == true)
        case "tree": return target.tree(params)
        case "click": return await target.click(params)
        case "type": return await target.type(params)
        case "press": return await target.press(params)
        case "perform": return target.perform(params)
        case "paste": return await target.paste(params)
        case "scroll": return target.scroll(params)
        default: return Self.failure(.badArgs, "Unknown GUI Sandbox action \"\(action)\".")
        }
    }

    func status(_ session: GUISandboxSession) -> [String: Any] {
        // The host asks twice a second while the user has the apps; the sweep asks the apps.
        pruneExited(session, askingApps: false)
        return [
            "ok": true,
            "enabled": enabled,
            "paused": session.paused || session.userDriving,
            "held": session.paused,
            "uncollected": session.recorder != nil,
            "accessibility": Self.hasAccessibility,
            "screen_recording": VirtualDisplayCapture.hasScreenRecording,
            "display_active": display.isActive,
            "simulator_allowed": allowSimulator,
            "apps": session.apps.map { ["pid": Int($0.pid), "name": $0.name] },
        ]
    }

    /// Settings, per-session approval and permissions, in the order the user fixes them.
    private func gate(_ action: String, session: GUISandboxSession) async -> [String: Any]? {
        guard enabled else {
            return Self.failure(.disabled, "The GUI Sandbox is off in Pcode.app.")
        }
        if action == "close" { return nil }
        switch session.activation {
        case _ where access == .allow:
            break
        case .declined:
            return Self.failure(.declined, "The user declined the GUI Sandbox for this session.")
        case .granted:
            break
        case .unasked, .asking:
            switch await askActivation(session) {
            case true?: break
            case false?:
                return Self.failure(.declined, "The user declined the GUI Sandbox for this session.")
            case nil where !enabled:
                return Self.failure(.disabled, "The GUI Sandbox is off in Pcode.app.")
            case nil:
                return Self.failure(.unanswered, "The user hasn't allowed the GUI Sandbox for this session yet.")
            }
            // The answer may have come long after the sandbox was turned off or the pane closed.
            guard isLive(session) else {
                return Self.failure(.disabled, "The GUI Sandbox is off, or this session closed.")
            }
        }
        // A launch asks for its own app, once it knows which that is.
        if action != "launch", let app = session.apps.first(where: { $0.pid == session.lastPID }) ?? session.apps.last {
            let bundleID = NSRunningApplication(processIdentifier: app.pid)?.bundleIdentifier
            if let refusal = await require(Self.control(bundleID, name: app.name), session: session) { return refusal }
        }
        if ["screenshot", "record"].contains(action) { return await require(.screenRecording, session: session) }
        return nil
    }

    /// What it takes to control an app. Before 27.3 it's all or nothing, and a plain executable
    /// has no bundle ID to allow it by.
    private static func control(_ bundleID: String?, name: String) -> GUISandboxPermission {
        guard #available(macOS 27.3, *), let bundleID else { return .accessibility }
        return .app(bundleID: bundleID, name: name)
    }

    /// Ask for a permission if it's missing; the refusal when it still is.
    private func require(_ permission: GUISandboxPermission, session: GUISandboxSession) async -> [String: Any]? {
        if isGranted(permission) { return nil }
        let granted = await askPermission(permission, session: session)
        guard isLive(session) else {
            return Self.failure(.disabled, "The GUI Sandbox is off, or this session closed.")
        }
        return granted ? nil : Self.permissionFailure(permission)
    }

    /// Offer to open System Settings for a missing permission, then wait for the user to
    /// grant it there, so the agent's action goes on by itself. Stopping the turn ends the
    /// wait. Polls because macOS doesn't announce a grant.
    private func askPermission(_ permission: GUISandboxPermission, session: GUISandboxSession) async -> Bool {
        guard let request = session.requestPermission, !session.askingPermission,
              !session.settledPermissions.contains(permission) else { return false }
        session.askingPermission = true
        defer { session.askingPermission = false }
        var deadline: ContinuousClock.Instant?
        var finished = false
        let duringTurn = session.isTurnRunning()
        request(permission) { [weak self, weak session] answer in
            guard let self, !finished else { return }
            switch answer {
            case true?:
                self.openSettings(permission)
                deadline = .now + self.grantTimeout
                if !permission.appliesWithoutRelaunch {
                    session?.settledPermissions.insert(permission)
                    finished = true
                }
            case false?:
                session?.settledPermissions.insert(permission)
                finished = true
            case nil: finished = true
            }
        }
        // Only the prompt just shown: by the time the wait ends, another may be up.
        let takeDown = finished ? nil : session.settlePrompt
        var stopped = false
        var limited = isLimitedToChosenApps(permission)
        while !finished, isLive(session), !isGranted(permission), deadline.map({ .now < $0 }) ?? true {
            try? await Task.sleep(for: grantPoll)
            stopped = duringTurn && !session.isTurnRunning()
            if stopped { break }
            // They just picked Choose Apps: say now that it isn't enough, not after the timeout.
            let wasLimited = limited
            limited = isLimitedToChosenApps(permission)
            if permission == .accessibility, limited, !wasLimited { break }
        }
        // They were asked and kept Choose Apps: that's an answer, so don't ask at every key press.
        if !finished, !stopped, limited, permission == .accessibility { session.settledPermissions.insert(permission) }
        finished = true
        // Granted in System Settings while the prompt still showed, or the sandbox went off.
        takeDown?(nil)
        return !stopped && isGranted(permission)
    }

    /// Ask once, however many actions arrive while the prompt shows: later callers wait
    /// for the same answer. Only an explicit "Don't Allow" sticks; a dismissed or
    /// replaced prompt (nil) asks again next time.
    private func askActivation(_ session: GUISandboxSession) async -> Bool? {
        guard let request = session.requestActivation else {
            session.activation = .granted
            return true
        }
        let first = session.activation != .asking
        session.activation = .asking
        let answer: Bool? = await withCheckedContinuation { continuation in
            session.activationWaiters.append(continuation)
            guard first else { return }
            request { [weak session] answer in
                guard let session, session.activation == .asking else { return }
                session.activation = answer.map { $0 ? .granted : .declined } ?? .unasked
                let waiters = session.activationWaiters
                session.activationWaiters.removeAll()
                for waiter in waiters { waiter.resume(returning: answer) }
            }
        }
        return answer
    }

    // MARK: Recording

    private func startRecording(
        _ session: GUISandboxSession, displayID: CGDirectDisplayID, isSmooth: Bool
    ) async -> [String: Any] {
        guard session.recorder?.isRecording != true, !session.startingRecording else {
            return Self.failure(.badArgs, "This session is already recording.")
        }
        session.startingRecording = true
        defer { session.startingRecording = false }
        do {
            let recorder = try await GUIRecorder.start(
                displayID: displayID, scope: session.captureScope(), windows: session.onScreenWindows().map(\.frame),
                isSmooth: isSmooth)
            // The pane closed, or the user paused it, while the capture started.
            guard isLive(session), !session.paused, !session.apps.isEmpty else {
                if let left = await recorder.finish().value { try? FileManager.default.removeItem(at: left.file) }
                return Self.failure(.paused, "The recording didn't start: the user took the app over, or it is gone.")
            }
            let earlier = session.recorder
            session.recorder = recorder
            let started = "Recording. Clicks, keys and scrolling are marked on the video, and still stretches are cut."
            // One that ended by itself and was never collected.
            guard let earlier, let saved = await earlier.finish().value else { return ["ok": true, "message": started] }
            return ["ok": true, "path": saved.file.path, "message": "\(started) Your previous recording: \(saved.message)"]
        } catch {
            return Self.failure(.noDisplay, "Couldn't record the virtual display: \(error.localizedDescription)")
        }
    }

    private func stopRecording(_ session: GUISandboxSession) async -> [String: Any] {
        guard let recorder = session.recorder else {
            return Self.failure(.badArgs, "Nothing is being recorded.")
        }
        let recording = await recorder.finish().value
        if session.recorder === recorder { session.recorder = nil }
        guard let recording else { return Self.failure(.noDisplay, "Nothing was captured, or the video couldn't be saved.") }
        return ["ok": true, "path": recording.file.path, "seconds": recording.duration, "message": recording.message]
    }

    private static func inUse(_ session: GUISandboxSession) -> [String: Any]? {
        guard session.paused || session.userDriving, !session.apps.isEmpty else { return nil }
        return failure(.paused, "The user is using the app, so it wasn't closed.")
    }

    /// Closing the last app ends a recording. Save it first, while the app is still there,
    /// and hand it over with the reply.
    private func closeSaving(_ params: [String: Any], session: GUISandboxSession) async -> [String: Any] {
        // An app that already quit must not count as one that stays.
        pruneExited(session)
        let pids = session.apps.map(\.pid)
        let closesAll = params["pid"] == nil || pids.allSatisfy { Int($0) == (params["pid"] as? NSNumber)?.intValue }
        guard closesAll, let recorder = session.recorder else { return close(params, session: session) }
        _ = await recorder.finish().value
        // They may have started while it was saved.
        if var refusal = Self.inUse(session) {
            refusal["error"] = "\(refusal["error"] ?? "") Your recording has ended; collect it by stopping it."
            return refusal
        }
        var reply = close(params, session: session)
        guard reply["ok"] as? Bool == true else {
            // Such as a PID that has already quit.
            reply["error"] = "\(reply["error"] ?? "") Your recording has ended; collect it by stopping it."
            return reply
        }
        let saved = await stopRecording(session)
        guard let path = saved["path"] else { return reply }
        reply["path"] = path
        reply["message"] = "\(reply["message"] ?? "") \(saved["message"] ?? "")"
        return reply
    }

    private func close(_ params: [String: Any], session: GUISandboxSession) -> [String: Any] {
        pruneExited(session)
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
        for pid in pids {
            if session.isSimulator(pid) {
                letGo(ofSimulator: pid, session: session)
            } else {
                quit(pid, session: session)
            }
        }
        releaseIfUnused(session)
        updateSweep()
        return ["ok": true, "closed": pids.map(Int.init), "message": "Closed \(pids.count) app(s)."]
    }

    private func launch(_ params: [String: Any], session: GUISandboxSession) async -> [String: Any] {
        let target = (params["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let args = (params["args"] as? [Any])?.compactMap { $0 as? String } ?? []
        guard !target.isEmpty else { return Self.failure(.badArgs, "Give an app path, executable or bundle id.") }
        let resolved: GUILauncher.Target
        switch GUILauncher.resolve(target, directory: session.directory, allowSimulator: allowSimulator) {
        case .failure(let failure): return failure.reply
        case .success(let value): resolved = value
        }
        if let refusal = await require(Self.control(resolved.bundleID, name: resolved.name), session: session) { return refusal }
        // Settings may have changed while the user was granting it.
        guard !session.paused, !resolved.isSimulator || allowSimulator else {
            return Self.failure(.paused, "The user paused the sandbox or turned off iOS Simulator meanwhile.")
        }
        switch display.acquire(session.holderKey) {
        case .failure(let error): return Self.failure(.noDisplay, error.description)
        case .success: break
        }
        let launched: GUILauncher.Launched
        var deviceHub: DeviceHubWindow?
        do {
            session.pendingLaunches += 1
            defer { session.pendingLaunches -= 1 }
            if case .deviceHub(let app) = resolved.kind {
                let window = try await DeviceHub.open(args, app: app).get()
                deviceHub = window
                launched = GUILauncher.Launched(pid: window.pid, name: resolved.name, process: nil)
            } else {
                launched = try await GUILauncher.launch(resolved, args: args, directory: session.directory)
            }
        } catch let refusal as GUIRefusal {
            releaseIfUnused(session)
            return refusal.reply
        } catch {
            releaseIfUnused(session)
            return Self.failure(.launchFailed, "\(target) did not start: \(error.localizedDescription)")
        }
        let interrupted = Self.failure(.disabled, "The session closed, the sandbox was turned off, or the user paused it while \(target) started.")
        if let deviceHub, !adopt(deviceHub, session: session) {
            releaseIfUnused(session)
            return interrupted
        }
        session.admit(launched.pid, name: launched.name, simulator: resolved.isSimulator)
        if let process = launched.process { session.processes[launched.pid] = process }
        // The pane closed or the sandbox went off while the app started: don't leave it
        // running, unowned.
        guard isLive(session), !session.paused, !resolved.isSimulator || allowSimulator else {
            if !resolved.isSimulator { quit(launched.pid, session: session) } else { letGo(ofSimulator: launched.pid, session: session) }
            releaseIfUnused(session)
            return interrupted
        }
        updateSweep()
        // Give the app a moment to open its first window, then put it on the display.
        var windows = 0
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(250))
            guard isLive(session), !session.takenOver, session.apps.contains(where: { $0.pid == launched.pid }),
                  display.bounds != nil else { break }
            windows = await gather(session, all: true)
            if windows > 0, session.deviceHub?.isReady != false { break }
        }
        var note = windows > 0 ? "\(windows) window(s) on the GUI Sandbox" : "no window yet; it is moved there when one opens"
        if !session.apps.contains(where: { $0.pid == launched.pid }) { note = "it has already quit" }
        if resolved.isSimulator, session.deviceHub?.isReady == false {
            note += ". \(DeviceHubWindow.unreadable)"
        }
        return [
            "ok": true, "pid": Int(launched.pid), "name": launched.name, "windows": windows,
            "message": "Launched \(launched.name) (pid \(launched.pid)); \(note).",
        ]
    }

    // MARK: Replies

    enum Code: String {
        case disabled, declined, permission, paused, unanswered
        case notAllowed = "not_allowed", staleRef = "stale_ref", secureField = "secure_field"
        case locked
        case noDisplay = "no_display", noApp = "no_app", badArgs = "bad_args", launchFailed = "launch_failed"
    }

    static func failure(_ code: Code, _ error: String) -> [String: Any] {
        ["ok": false, "code": code.rawValue, "error": error]
    }

    /// An action that can't be done by pressing a control or filling in a field.
    static func inputFailure() -> [String: Any] {
        var reply = permissionFailure(.accessibility)
        reply["error"] = "macOS lets Pcode control only chosen apps, so it can't send them keys, scroll, or click where there is no control. Clicking controls and typing into fields still work."
        reply["needs_input"] = true
        return reply
    }

    static func permissionFailure(_ permission: GUISandboxPermission) -> [String: Any] {
        var reply = failure(.permission, "Pcode.app lacks the \(permission.name) permission.")
        reply["permission"] = permission.code
        reply["pane"] = permission.paneTitle
        reply["steps"] = permission.steps
        return reply
    }
}
