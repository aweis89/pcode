import AppKit

/// A session's apps on the GUI Sandbox display, as its sidebar row marks them.
struct GUISandboxUse: Equatable {
    let apps: [String]
    /// The user took them over, so the agent waits.
    let isUsers: Bool

    init?(apps: [String], isUsers: Bool) {
        guard !apps.isEmpty else { return nil }
        self.apps = apps
        self.isUsers = isUsers
    }

    var help: String {
        var seen = Set<String>()
        let names = apps.filter { seen.insert($0).inserted }.formatted(.list(type: .and))
        return "Using the GUI Sandbox: \(names)" + (isUsers ? " (you have control)" : "")
    }
}

/// One coding session's slice of the GUI Sandbox: the apps it has, what it may drive,
/// and whether the user has paused it or taken its apps back.
@MainActor
final class GUISandboxSession: ObservableObject, Identifiable {
    struct App: Equatable, Identifiable {
        let pid: pid_t
        let name: String
        var id: pid_t { pid }
    }

    let id: String
    /// Where relative launch paths resolve from: the session's working directory.
    var directory: String

    @Published private(set) var apps: [App] = []
    /// Each launch uses this session's display holder before its app is admitted.
    var pendingLaunches = 0
    @Published var paused = false {
        didSet {
            // Pausing refuses screenshots, so a recording can't carry on either.
            if paused {
                recorder?.finish(note: "The user took the app over.")
                needsLook = true
            }
            if paused != oldValue { onUserControl?(paused ? .taken : .released) }
        }
    }
    /// The recording under way, or an ended one the agent hasn't collected yet.
    @Published var recorder: GUIRecorder?
    var startingRecording = false
    /// The user's clicks and keys would end up in the agent's video: they wait for Take Over.
    var isRecording: Bool { startingRecording || recorder?.isRecording == true }
    /// The user just tried to use the apps while they are being recorded: ask if they mean it.
    @Published private(set) var offersTakeOver = false
    private var offerEnds: Task<Void, Never>?
    static let offerHold: Duration = .seconds(5)

    /// Whether the user's input must not reach the apps, offering them Take Over if so.
    func blocksUser() -> Bool {
        guard isRecording else { return false }
        if !offersTakeOver { offersTakeOver = true }
        offerEnds?.cancel()
        offerEnds = Task { [weak self] in
            try? await Task.sleep(for: Self.offerHold)
            if !Task.isCancelled { self?.offersTakeOver = false }
        }
        return true
    }

    /// The user has used the apps since the agent last saw them, so its next click or key
    /// would be meant for something that may be gone.
    var needsLook = false
    /// The user has been shown the agent's apps. Put away while they run, they stay away.
    private var introduced = false
    private var isShown: () -> Bool = { false }

    /// Shows the apps, by `show`, the first time the agent opens one.
    func introduce(isShown: @escaping () -> Bool, show: () -> Void) {
        guard !introduced else { return }
        introduced = true
        self.isShown = isShown
        show()
    }
    /// What the user does with the apps, for the session's host to tell the agent.
    enum UserControl: String { case used, taken, released, closed }
    var onUserControl: ((UserControl) -> Void)?
    /// The user brought the apps to their own display; the sweep leaves them there.
    @Published var takenOver = false
    /// What the user said about each app when asked, by `GUISandboxApp.key`.
    var answers: [String: Bool] = [:]
    /// The question about an app that's showing.
    var prompt: GUISandboxAppPrompt?

    /// The user clicked or typed in an app in Pcode moments ago, which holds the agent off.
    @Published private(set) var userDriving = false
    private var userStops: Timer?
    static let userHold: TimeInterval = 2.5
    /// Where the agent just clicked, in global points, for whoever is watching.
    var onAgentPoint: ((CGPoint) -> Void)?
    /// The panel width that shows the apps at their own size.
    @Published var fitWidth: CGFloat?
    /// A picture of the apps is up.
    @Published var hasPicture = false
    /// What became of the app that went last, to say so while the panel is still open.
    @Published private(set) var lastClosed: String?
    func forgetLastClosed() { lastClosed = nil }
    /// Whether the apps have any window to show.
    @Published var hasWindows = true
    /// Why the apps can't be shown.
    @Published var streamProblem: String?
    /// The view of the apps, kept so hiding the tab doesn't lose the keyboard's target.
    private(set) lazy var surface = GUISandboxSurface(session: self)

    func userActed() {
        needsLook = true
        if !userDriving {
            userDriving = true
            onUserControl?(.used)
        }
        if let userStops { return userStops.fireDate = Date(timeIntervalSinceNow: Self.userHold) }
        let timer = Timer(timeInterval: Self.userHold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.userStops = nil
                self?.userDriving = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        userStops = timer
    }

    /// The agent just did something in its apps. Held a while, since it thinks between actions.
    @Published private(set) var agentActive = false
    private var agentStops: Task<Void, Never>?
    static let agentHold: Duration = .seconds(4)

    func agentActed() {
        if !agentActive { agentActive = true }
        agentStops?.cancel()
        agentStops = Task { [weak self] in
            try? await Task.sleep(for: Self.agentHold)
            guard !Task.isCancelled else { return }
            self?.agentActive = false
        }
    }

    private(set) var allowlist = GUIAllowlist()
    var denied: Set<String> {
        get { allowlist.denied }
        set { allowlist.denied = newValue }
    }
    /// Apps that were closed rather than quitting by themselves, for a launch still waiting on one.
    var closedPIDs: Set<pid_t> = []
    /// Where the windows of apps that were already open belong.
    private(set) var homes: [CGWindowID: CGRect] = [:]
    /// The simulator's window when Device Hub shows it. The rest of that app is off limits.
    var deviceHub: DeviceHubWindow?
    /// `Process` handles for launched executables, to terminate them on close.
    var processes: [pid_t: Process] = [:]
    /// The latest `tree`'s refs; a new tree replaces them all.
    var refs: [String: GUIAXNode] = [:]
    /// How many refs earlier trees gave out. A ref is never used again, so an old one is
    /// refused instead of naming something else.
    var refsGiven = 0
    /// The app the last action went to: the default target for typing and keys.
    var lastPID: pid_t?
    /// Asks about an app in the session's composer. The answer is nil when there was none:
    /// dismissed, replaced, or another prompt was showing. Nil approves without asking (tests).
    var requestApp: ((GUISandboxApp, @escaping (GUISandboxAnswer?) -> Void) -> Void)?
    /// Offers, in the composer, to open System Settings for a missing permission: true opens
    /// it, false is Not Now, and nil is no answer. Nil never asks (tests).
    var requestPermission: ((GUISandboxPermission, @escaping (Bool?) -> Void) -> Void)?
    /// An action is asking for a permission or waiting for its grant; others just fail.
    var askingPermission = false
    /// macOS lets Pcode press this session's controls but drops the keys and scrolling it sends.
    @Published var inputLimited = false
    /// Permissions not offered again this session: the user said "Not Now", or was sent to
    /// grant one that only shows after a relaunch.
    var settledPermissions: Set<GUISandboxPermission> = []
    /// Whether the agent's turn is running: stopping it abandons a wait for a grant.
    var isTurnRunning: () -> Bool = { false }
    /// Answers the prompt it put up, if still showing, and removes it.
    var settlePrompt: ((Bool?) -> Void)?

    init(id: String, directory: String) {
        self.id = id
        self.directory = directory
    }

    // A launch can finish after the pane closes and reopens with the same ID.
    // Its eventual release must only ever refer to this instance.
    let holderKey = "session:" + UUID().uuidString

    func admit(_ pid: pid_t, name: String, simulator: Bool = false) {
        if simulator { allowlist.simulator = pid } else { allowlist.admit(pid) }
        if !apps.contains(where: { $0.pid == pid }) { apps.append(App(pid: pid, name: name)) }
        lastPID = pid
    }

    /// Use an app that was already open. It is the user's: never quit, and given back.
    func borrow(_ pid: pid_t, name: String) {
        allowlist.borrow(pid)
        if !apps.contains(where: { $0.pid == pid }) { apps.append(App(pid: pid, name: name)) }
        lastPID = pid
    }

    func isBorrowed(_ pid: pid_t) -> Bool { allowlist.borrowed.contains(pid) }

    /// Remember where the user's own windows are, before they go to `display`.
    func rememberHomes(display: CGRect) {
        for window in windows(of: runningPIDs().filter(isBorrowed)) {
            guard let id = window.windowID, !window.isFullScreen else { continue }
            let frame = window.frame
            if !frame.isNull, !VirtualDisplayGeometry.overlaps(frame, display) { homes[id] = frame }
        }
    }

    func forget(_ pid: pid_t) {
        let staysOpen = isBorrowed(pid) && Self.isAlive(pid)
        allowlist.remove(pid)
        if allowlist.borrowed.isEmpty { homes = [:] }
        if deviceHub?.pid == pid { deviceHub = nil }
        processes.removeValue(forKey: pid)
        if let app = apps.first(where: { $0.pid == pid }) {
            lastClosed = staysOpen ? "\(app.name) is back on your screen" : "\(app.name) closed"
        }
        apps.removeAll { $0.pid == pid }
        if lastPID == pid { lastPID = apps.last?.pid }
        // However the last app went, nothing is left to record.
        if apps.isEmpty {
            recorder?.finish(note: "The app is gone.")
            endUserControl()
            needsLook = false  // Nothing left to have changed.
            // Still watching: closing the empty tab then says nothing about the next app.
            if isShown() { introduced = false }
        }
    }

    /// The last app went, and Hand Back with it: the agent would wait for that for ever.
    private func endUserControl() {
        guard paused else { return }
        let report = onUserControl
        onUserControl = nil  // Nobody handed anything back.
        takenOver = false
        paused = false
        onUserControl = report
        report?(.closed)
    }

    func isSimulator(_ pid: pid_t) -> Bool { allowlist.simulator == pid }

    func allows(_ pid: pid_t, process: GUIProcessInfo = .live) -> Bool {
        allowlist.allows(pid, process: process)
    }

    /// Running GUI processes this session may drive: its roots and their app children.
    func runningPIDs(process: GUIProcessInfo = .live) -> [pid_t] {
        var pids = Set(allowlist.roots.filter { Self.isAlive($0) && allowlist.allows($0, process: process) })
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            let pid = app.processIdentifier
            if !pids.contains(pid), allowlist.allows(pid, process: process) { pids.insert(pid) }
        }
        return pids.sorted()
    }

    /// The windows this session may see and move: all of its apps', but one of Device Hub's.
    func windows(of pids: [pid_t]) -> [AXElement] {
        pids.flatMap { pid -> [AXElement] in
            if let deviceHub, deviceHub.pid == pid { return [deviceHub.window].compactMap { $0 } }
            return AXElement.application(pid).windows
        }
    }

    func windows() -> [AXElement] { windows(of: runningPIDs()) }

    /// The app keys go to when none is named: the last one used. One started through another
    /// program (`npm start`) isn't the process that was launched, but one that process started.
    var keyPID: pid_t? {
        guard let used = lastPID ?? apps.last?.pid else { return nil }
        let open = onScreenWindows().map(\.pid)
        if open.contains(used) { return used }
        var started = GUIAllowlist()
        started.admit(used)
        return open.first { started.allows($0) } ?? used
    }

    /// Electron and Chromium build their accessibility tree only when asked, each process once.
    func askForTrees() {
        let running = Set(runningPIDs())
        // A number may be another process's by now.
        askedForTree.formIntersection(running)
        for pid in running.subtracting(askedForTree) where pid != deviceHub?.pid {
            if AXElement.application(pid).askForTree() { askedForTree.insert(pid) }
        }
    }
    private var askedForTree: Set<pid_t> = []

    /// The every-second sweep is still waiting for an app's answer.
    var isSweeping = false
    private var backoff = GUISandboxBackoff()

    /// What the next sweep does; `all` includes apps that haven't been answering.
    func nextSweep(onto display: CGRect?, taken: [CGRect], all: Bool) -> GUISandboxSweep {
        let running = runningPIDs()
        backoff.keep(only: running)
        askedForTree.formIntersection(running)
        let pids = running.filter { all || backoff.isDue($0) }
        let unasked = Set(pids).subtracting(askedForTree).subtracting([deviceHub?.pid].compactMap { $0 })
        return GUISandboxSweep(pids: pids, unasked: unasked, deviceHub: deviceHub, display: display, taken: taken)
    }

    func record(_ report: GUISandboxSweep.Report, of sweep: GUISandboxSweep) {
        backoff.record(sweep.pids, stuck: report.stuck)
        askedForTree.formUnion(report.asked)
    }

    /// Its windows on screen, front to back.
    func onScreenWindows() -> [GUIWindow] { onScreenWindows(of: Set(runningPIDs())) }

    private func onScreenWindows(of pids: Set<pid_t>) -> [GUIWindow] {
        GUIWindow.onScreen().filter { pids.contains($0.pid) && ($0.pid != deviceHub?.pid || $0.id == deviceHub?.id) }
    }

    /// What pictures of the display may show of it. Asked several times a second, so it goes
    /// by the window's number alone; `pruneExited` lets go of one that shows something else.
    func captureScope() -> GUICaptureScope {
        let pids = Set(runningPIDs())
        guard let deviceHub, pids.contains(deviceHub.pid) else { return GUICaptureScope(pids: pids) }
        return GUICaptureScope(pids: pids, windows: Set(onScreenWindows(of: pids).map(\.id)))
    }

    /// Drop apps whose process has exited. Returns whether any did. Without `askingApps`, only
    /// what the system knows counts, so no app can keep it waiting.
    @discardableResult
    func pruneExited(askingApps: Bool = true) -> Bool {
        // Device Hub lives on without the simulator's window, but there is nothing left to use.
        let lost = deviceHub.map { askingApps ? $0.isLost : !$0.exists } ?? false
        let dead = apps.map(\.pid).filter { !Self.isAlive($0) || lost && $0 == deviceHub?.pid }
        for pid in dead { forget(pid) }
        // A child (Electron under npm) can exit while its root lives on; never keep
        // sending to its number, which the system may hand to another process.
        if let last = lastPID, !Self.isAlive(last) { lastPID = apps.last?.pid }
        return !dead.isEmpty
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
