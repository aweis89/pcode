import AppKit
import Testing
@testable import Ghostty

/// A fake accessibility element.
private final class FakeNode: PCodeGUIAXNode {
    let pid: pid_t
    let role: String
    var subrole = ""
    var title = ""
    var label = ""
    var value = ""
    var frame: CGRect
    var isEnabled = true
    var isFocused = false
    var children: [PCodeGUIAXNode] = []
    var isAlive = true

    init(pid: pid_t = 100, role: String, title: String = "", frame: CGRect = .null) {
        self.pid = pid
        self.role = role
        self.title = title
        self.frame = frame
    }
}

private final class FakeBackend: PCodeVirtualDisplayBackend {
    var created = 0
    var fail: String?
    var placedAt: CGPoint?
    var physical: [CGRect] = [CGRect(x: 0, y: 0, width: 1512, height: 982)]

    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), PCodeVirtualDisplayError> {
        if let fail { return .failure(.init(description: fail)) }
        created += 1
        return .success((CGDirectDisplayID(900 + created), NSObject()))
    }

    func place(_ id: CGDirectDisplayID, at origin: CGPoint) { placedAt = origin }
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] { physical }
    func bounds(of id: CGDirectDisplayID) -> CGRect {
        CGRect(origin: placedAt ?? .zero, size: PCodeVirtualDisplay.size)
    }

    /// A display another process has online.
    var existing: CGDirectDisplayID?
    /// What the provider makes when asked (nil: no provider running).
    var provider: CGDirectDisplayID?
    var providerRequests = 0
    var locked = 0

    func existingDisplay() -> CGDirectDisplayID? { existing }
    func isOnline(_ id: CGDirectDisplayID) -> Bool { id == existing }
    func requestFromProvider() -> Bool {
        guard let provider else { return false }
        providerRequests += 1
        existing = provider
        return true
    }
    func withCreationLock<T>(_ body: () -> T) -> T {
        locked += 1
        return body()
    }
}

/// A process table: `parents[child] = parent`, bundle ids by pid.
private func processes(
    parents: [pid_t: pid_t] = [:], bundles: [pid_t: String] = [:], own: pid_t = 1
) -> PCodeGUIProcessInfo {
    PCodeGUIProcessInfo(parent: { parents[$0] }, bundleID: { bundles[$0] }, ownPID: own)
}

struct PCodeGUISandboxAllowlistTests {
    @Test func onlyLaunchedProcessesAndTheirChildrenAreAllowed() {
        var list = PCodeGUIAllowlist()
        list.admit(200)
        let table = processes(parents: [201: 200, 202: 201, 300: 50])
        #expect(list.allows(200, process: table))
        #expect(list.allows(202, process: table))  // grandchild, e.g. Electron under npm
        #expect(!list.allows(300, process: table))  // some other app
        #expect(!list.allows(0, process: table))
    }

    @Test func pcodeItselfAndPasswordManagersAreRefusedEvenIfAdmitted() {
        var list = PCodeGUIAllowlist()
        list.admit(10)
        list.admit(20)
        list.admit(30)
        let table = processes(bundles: [20: "com.1password.1password", 30: "com.apple.keychainaccess"], own: 10)
        #expect(!list.allows(10, process: table))
        #expect(!list.allows(20, process: table))
        #expect(!list.allows(30, process: table))
    }

    @Test func simulatorIsAllowedOnlyWhileAdmittedAndRemovedCleanly() {
        var list = PCodeGUIAllowlist()
        #expect(!list.allows(77, process: processes()))
        list.simulator = 77
        #expect(list.allows(77, process: processes()))
        list.remove(77)
        #expect(list.isEmpty)
    }

    @Test func parentCyclesTerminate() {
        var list = PCodeGUIAllowlist()
        list.admit(5)
        #expect(!list.allows(40, process: processes(parents: [40: 41, 41: 40])))
    }

    @Test func refusedBundlesMatchPrefixesAndExactIDs() {
        #expect(PCodeGUIRefusals.isRefused(bundleID: "com.bitwarden.desktop"))
        #expect(PCodeGUIRefusals.isRefused(bundleID: "COM.APPLE.PASSWORDS"))
        #expect(!PCodeGUIRefusals.isRefused(bundleID: "com.apple.Passwordsmith"))
        #expect(!PCodeGUIRefusals.isRefused(bundleID: "com.example.devapp"))
        #expect(!PCodeGUIRefusals.isRefused(bundleID: nil))
    }
}

struct PCodeGUISandboxGeometryTests {
    let display = CGRect(x: 1512, y: 982, width: 1920, height: 1080)

    @Test func displaySitsDiagonallyOffTheUnionOfPhysicalDisplays() {
        let origin = PCodeVirtualDisplayGeometry.diagonalOrigin(beside: [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: -1920, y: -200, width: 1920, height: 1080),
        ])
        #expect(origin == CGPoint(x: 1512, y: 982))
        #expect(PCodeVirtualDisplayGeometry.diagonalOrigin(beside: []) == .zero)
    }

    @Test func agentPointsScaleOntoTheDisplay() throws {
        let corner = try #require(PCodeVirtualDisplayGeometry.global(fromAgent: .zero, display: display))
        #expect(corner.x >= display.minX && corner.y >= display.minY)
        let middle = try #require(PCodeVirtualDisplayGeometry.global(fromAgent: CGPoint(x: 720, y: 405), display: display))
        #expect(middle == CGPoint(x: display.midX, y: display.midY))
    }

    @Test func pointsOutsideTheAgentSpaceAreRefused() {
        for point in [CGPoint(x: -1, y: 10), CGPoint(x: 1440, y: 10), CGPoint(x: 10, y: 810),
                      CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: CGFloat.infinity, y: 0)] {
            #expect(PCodeVirtualDisplayGeometry.global(fromAgent: point, display: display) == nil)
        }
    }

    @Test func clampingKeepsEveryPointStrictlyOnTheDisplay() {
        let far = PCodeVirtualDisplayGeometry.clamp(CGPoint(x: -5000, y: 99999), to: display)
        #expect(display.contains(far))
        let edge = try? #require(PCodeVirtualDisplayGeometry.global(fromAgent: CGPoint(x: 1439.99, y: 809.99), display: display))
        #expect(edge.map(display.contains) == true)
    }

    @Test func guardsRefuseBadPointsAndForeignWindows() {
        if case .success = PCodeGUIGuards.point(x: 2000, y: 10, display: display) { Issue.record("accepted off-display point") }
        if case .success = PCodeGUIGuards.point(x: "a", y: 10, display: display) { Issue.record("accepted non-number") }
        let point = CGPoint(x: 1600, y: 1000)
        let windows: [(pid: pid_t, frame: CGRect)] = [(9, CGRect(x: 1550, y: 990, width: 100, height: 100)),
                                                     (5, CGRect(x: 1512, y: 982, width: 800, height: 600))]
        // The frontmost window at the point is someone else's: refused, not passed through.
        if case .failure(let refusal) = PCodeGUIGuards.owner(at: point, windows: windows, allows: { $0 == 5 }) {
            #expect(refusal.code == .notAllowed)
        } else {
            Issue.record("clicked through to a foreign window")
        }
        if case .success(let pid) = PCodeGUIGuards.owner(at: point, windows: Array(windows.dropFirst()), allows: { $0 == 5 }) {
            #expect(pid == 5)
        } else {
            Issue.record("refused an allowed window")
        }
    }

    @Test func windowPlacementFitsTheDisplay() {
        let onIt = CGRect(x: 1600, y: 1000, width: 400, height: 300)
        #expect(PCodeVirtualDisplayGeometry.placement(for: onIt, on: display) == onIt)
        let huge = PCodeVirtualDisplayGeometry.placement(for: CGRect(x: 0, y: 0, width: 5000, height: 4000), on: display, index: 3)
        #expect(display.contains(huge))
    }
}

struct PCodeGUISandboxTreeTests {
    let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test @MainActor func secureFieldValuesAreRedactedAndTypingIsRefused() {
        let field = FakeNode(role: "AXSecureTextField", frame: CGRect(x: 10, y: 10, width: 200, height: 20))
        field.value = "hunter2"
        let subroled = FakeNode(role: "AXTextField", frame: CGRect(x: 10, y: 40, width: 200, height: 20))
        subroled.subrole = "AXSecureTextField"
        subroled.value = "s3cret"
        let window = FakeNode(role: "AXWindow", title: "Login", frame: display)
        window.children = [field, subroled]
        let tree = PCodeGUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 50)
        #expect(!tree.text.contains("hunter2"))
        #expect(!tree.text.contains("s3cret"))
        #expect(tree.text.contains("value=[REDACTED]"))
        #expect(PCodeGUIGuards.typingRefusal(field)?.code == .secureField)
        #expect(PCodeGUIGuards.typingRefusal(subroled)?.code == .secureField)
        #expect(PCodeGUIGuards.typingRefusal(FakeNode(role: "AXTextField")) == nil)
    }

    @Test func linesCarryRefsAgentBoundsAndState() {
        let button = FakeNode(role: "AXButton", title: "Save", frame: CGRect(x: 960, y: 540, width: 160, height: 48))
        button.isEnabled = false
        button.isFocused = true
        let line = PCodeGUIAXTree.line(ref: "@g1", node: button, display: display)
        #expect(line == "@g1 AXButton \"Save\" [720,405 120x36] disabled focused")
    }

    @Test func treeIsBoundedAndSaysSo() {
        let window = FakeNode(role: "AXWindow", title: "Main", frame: display)
        window.children = (0..<50).map { FakeNode(role: "AXButton", title: "B\($0)", frame: CGRect(x: 10, y: 10, width: 10, height: 10)) }
        let tree = PCodeGUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 10)
        #expect(tree.refs.count == 10)
        #expect(tree.truncated)
        #expect(tree.lines.last?.contains("truncated") == true)
    }

    @Test func untitledContainersAndOffDisplayElementsAreSkipped() {
        let group = FakeNode(role: "AXGroup")
        let inside = FakeNode(role: "AXButton", title: "OK", frame: CGRect(x: 5, y: 5, width: 20, height: 20))
        group.children = [inside]
        let offscreen = FakeNode(role: "AXButton", title: "Elsewhere", frame: CGRect(x: -900, y: 0, width: 50, height: 20))
        let window = FakeNode(role: "AXWindow", title: "W", frame: display)
        window.children = [group, offscreen]
        let tree = PCodeGUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 20)
        #expect(tree.refs.count == 2)  // window and OK
        #expect(!tree.text.contains("AXGroup"))
        #expect(!tree.text.contains("Elsewhere"))
    }

    @Test func queryMatchesTitlesButNeverSecureValues() {
        let field = FakeNode(role: "AXSecureTextField", frame: CGRect(x: 1, y: 1, width: 5, height: 5))
        field.value = "needle"
        let button = FakeNode(role: "AXButton", title: "Needle finder", frame: CGRect(x: 1, y: 1, width: 5, height: 5))
        let window = FakeNode(role: "AXWindow", title: "W", frame: display)
        window.children = [field, button]
        let tree = PCodeGUIAXTree.build(windows: [window], display: display, query: "needle", maxNodes: 20)
        #expect(tree.refs.count == 1)
        #expect(tree.text.contains("Needle finder"))
    }

    @Test @MainActor func staleAndForeignRefsAreRefused() {
        let mine = FakeNode(pid: 100, role: "AXButton")
        let theirs = FakeNode(pid: 999, role: "AXButton")
        let gone = FakeNode(pid: 100, role: "AXButton")
        gone.isAlive = false
        let refs: [String: PCodeGUIAXNode] = ["@g1": mine, "@g2": theirs, "@g3": gone]
        let allows: (pid_t) -> Bool = { $0 == 100 }
        func code(_ ref: String) -> PCodeGUISandbox.Code? {
            if case .failure(let refusal) = PCodeGUIGuards.node(for: ref, refs: refs, allows: allows) { return refusal.code }
            return nil
        }
        #expect(code("@g1") == nil)
        #expect(code("g1") == nil)
        #expect(code("@g2") == .notAllowed)
        #expect(code("@g3") == .staleRef)
        #expect(code("@g9") == .staleRef)
    }
}

struct PCodeGUISandboxLifecycleTests {
    @Test @MainActor func displayIsCreatedOnceAndDestroyedWhenTheLastHolderLeaves() {
        let backend = FakeBackend()
        let display = PCodeVirtualDisplay(backend: backend)
        #expect(display.state == .idle)
        guard case .success(let id) = display.acquire("a") else { Issue.record("no display"); return }
        #expect(display.acquire("b") == .success(id))
        #expect(backend.created == 1)
        #expect(backend.placedAt == CGPoint(x: 1512, y: 982))
        display.release("a")
        #expect(display.isActive)
        display.release("b")
        #expect(display.state == .idle)
        _ = display.acquire("c")
        #expect(backend.created == 2)
        display.teardown()
    }

    @Test @MainActor func anotherProcesssDisplayIsAdoptedNotRecreated() {
        let backend = FakeBackend()
        backend.existing = 77
        let display = PCodeVirtualDisplay(backend: backend, linger: 600)
        var rescued = 0
        display.addRescuer("x") { _ in rescued += 1 }
        #expect(display.acquire("a") == .success(77))
        #expect(backend.created == 0)
        #expect(backend.placedAt == nil)
        #expect(!display.ownsDisplay)
        // Its owner decides when it goes: releasing just forgets it, with no rescue.
        display.release("a")
        #expect(display.state == .idle)
        #expect(!display.isLingering)
        _ = display.acquire("b")
        display.teardown()
        #expect(rescued == 0)
        #expect(backend.created == 0)
    }

    @Test @MainActor func vanishedDisplayComesBackForEveryHolder() {
        let backend = FakeBackend()
        backend.existing = 77
        let display = PCodeVirtualDisplay(backend: backend, linger: 600)
        _ = display.acquire("a")
        _ = display.acquire("b")
        backend.existing = nil
        display.displayVanished(77)
        #expect(display.state == .idle)
        // Still placing windows: the next acquire brings a display back for both, so
        // "a" leaving can't take it from "b".
        #expect(display.holders == ["a", "b"])
        guard case .success = display.acquire("a") else { Issue.record("no display"); return }
        #expect(backend.created == 1)
        display.release("a")
        #expect(display.isActive)
        #expect(!display.isLingering)
        display.teardown()
    }

    @Test @MainActor func testProcessesAskTheProviderBeforeCreating() {
        let backend = FakeBackend()
        backend.provider = 55
        let display = PCodeVirtualDisplay(backend: backend)
        #expect(display.acquire("tests", providerWait: 1) == .success(55))
        #expect(backend.providerRequests == 1)
        #expect(backend.created == 0)
        display.teardown()

        // No provider running: fall back to making one, under the cross-process lock.
        let alone = FakeBackend()
        let fallback = PCodeVirtualDisplay(backend: alone)
        guard case .success = fallback.acquire("tests", providerWait: 1) else { Issue.record("no display"); return }
        #expect(alone.created == 1)
        #expect(alone.locked == 1)
        fallback.teardown()
    }

    @Test @MainActor func ownedDisplayLingersForTheNextHolder() {
        let backend = FakeBackend()
        let display = PCodeVirtualDisplay(backend: backend, linger: 600)
        guard case .success(let id) = display.acquire("a") else { Issue.record("no display"); return }
        display.release("a")
        #expect(display.isActive)
        #expect(display.isLingering)
        #expect(display.acquire("b") == .success(id))
        #expect(!display.isLingering)
        #expect(backend.created == 1)
        display.release("b")
        display.lingerExpired()
        #expect(display.state == .idle)
    }

    @Test @MainActor func leaseMakesTheDisplayWithoutHoldingIt() {
        let backend = FakeBackend()
        let display = PCodeVirtualDisplay(backend: backend, linger: 600)
        display.lease()
        #expect(display.ownsDisplay)
        #expect(display.holders.isEmpty)
        #expect(display.isLingering)
        display.lease()
        #expect(backend.created == 1)
        display.teardown()
        #expect(!display.isLingering)
    }

    @Test @MainActor func teardownRescuesWindowsFirst() {
        let display = PCodeVirtualDisplay(backend: FakeBackend())
        var rescued: [CGDirectDisplayID] = []
        display.addRescuer("x") { rescued.append($0) }
        guard case .success(let id) = display.acquire("a") else { Issue.record("no display"); return }
        display.teardown()
        #expect(rescued == [id])
        #expect(display.holders.isEmpty)
        display.removeRescuer("x")
        _ = display.acquire("a")
        display.release("a")
        #expect(rescued == [id])
    }

    @Test @MainActor func failureIsReportedAndRetried() {
        let backend = FakeBackend()
        backend.fail = "nope"
        let display = PCodeVirtualDisplay(backend: backend)
        #expect(display.acquire("a") == .failure(.init(description: "nope")))
        #expect(display.state == .unavailable("nope"))
        backend.fail = nil
        #expect(display.isActive == false)
        if case .failure = display.acquire("a") { Issue.record("did not retry") }
        display.teardown()
    }

    @Test @MainActor func systemTeardownResetsState() {
        let display = PCodeVirtualDisplay(backend: FakeBackend())
        guard case .success(let id) = display.acquire("a") else { Issue.record("no display"); return }
        display.displayVanished(id + 1)
        #expect(display.isActive)
        display.displayVanished(id)
        #expect(display.state == .idle)
        #expect(display.holders == ["a"])
        display.release("a")
        #expect(display.holders.isEmpty)
    }

    @Test @MainActor func lateLaunchCleanupCannotReleaseReplacementPane() {
        let display = PCodeVirtualDisplay(backend: FakeBackend())
        let sandbox = PCodeGUISandbox(display: display)
        let old = sandbox.session("same", directory: "/tmp")
        display.acquire(old.holderKey)
        sandbox.endSession(old.id)
        let replacement = sandbox.session(old.id, directory: "/tmp")
        display.acquire(replacement.holderKey)
        display.release(old.holderKey)
        #expect(display.holders == [replacement.holderKey])
        sandbox.endSession(replacement.id)
        #expect(!display.isActive)
    }

    @Test @MainActor func statusReleasesLastExitedAppEvenBeforeTheSweep() {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let display = PCodeVirtualDisplay(backend: FakeBackend(), linger: 600)
        defer { display.teardown() }
        let sandbox = PCodeGUISandbox(display: display, defaults: suite)
        let session = sandbox.session("s", directory: "/tmp")
        display.acquire(session.holderKey)
        session.admit(.max, name: "exited")
        session.pendingLaunches = 1
        _ = sandbox.status(session)
        #expect(session.apps.isEmpty)
        #expect(display.holders == [session.holderKey])
        session.pendingLaunches = 0
        session.admit(.max, name: "also exited")
        _ = sandbox.status(session)
        #expect(display.holders.isEmpty)
        #expect(display.isLingering)
    }

    @Test @MainActor func disabledSandboxRefusesEverythingButStatus() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = PCodeGUISandbox(display: PCodeVirtualDisplay(backend: FakeBackend()), defaults: suite)
        let session = sandbox.session("s", directory: "/tmp")
        let status = await sandbox.perform("status", params: [:], session: session)
        #expect(status["ok"] as? Bool == true)
        #expect(status["enabled"] as? Bool == false)
        let refused = await sandbox.perform("click", params: ["x": 1, "y": 1], session: session)
        #expect(refused["code"] as? String == "disabled")
    }

    @Test @MainActor func declinedActivationSticksForTheSession() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = PCodeGUISandbox(display: PCodeVirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.enabled = true
        let session = sandbox.session("s", directory: "/tmp")
        var asked = 0
        session.requestActivation = { decide in asked += 1; decide(false) }
        let first = await sandbox.perform("tree", params: [:], session: session)
        let second = await sandbox.perform("tree", params: [:], session: session)
        #expect(first["code"] as? String == "declined")
        #expect(second["code"] as? String == "declined")
        #expect(asked == 1)
    }

    @Test @MainActor func concurrentActionsShareOnePromptAndADismissalIsNotADecline() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = PCodeGUISandbox(display: PCodeVirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.enabled = true
        let session = sandbox.session("s", directory: "/tmp")
        var pending: [(Bool?) -> Void] = []
        session.requestActivation = { pending.append($0) }
        async let first = sandbox.perform("tree", params: [:], session: session)
        async let second = sandbox.perform("tree", params: [:], session: session)
        // Let both reach the prompt before answering it.
        for _ in 0..<50 where session.activationWaiters.count < 2 { await Task.yield() }
        #expect(pending.count == 1)
        pending.first?(nil)
        let replies = await [first, second]
        #expect(replies.allSatisfy { $0["code"] as? String == "unanswered" })
        #expect(session.activation == .unasked)
        // Asked again next time; an explicit refusal then sticks.
        session.requestActivation = { $0(false) }
        _ = await sandbox.perform("tree", params: [:], session: session)
        #expect(session.activation == .declined)
    }

    @Test @MainActor func endingASessionReleasesWaitersOnItsPrompt() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = PCodeGUISandbox(display: PCodeVirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.enabled = true
        let session = sandbox.session("s", directory: "/tmp")
        session.requestActivation = { _ in }  // Never answered.
        async let reply = sandbox.perform("tree", params: [:], session: session)
        for _ in 0..<50 where session.activationWaiters.isEmpty { await Task.yield() }
        sandbox.endSession("s")
        #expect(await reply["code"] as? String == "unanswered")
    }

    @Test @MainActor func unreadableFocusRefusesTextUnlessARefWasChecked() {
        #expect(PCodeGUIGuards.focusRefusal(nil, verifiedRef: false)?.code == .secureField)
        #expect(PCodeGUIGuards.focusRefusal(nil, verifiedRef: true) == nil)
        #expect(PCodeGUIGuards.focusRefusal(FakeNode(role: "AXTextField"), verifiedRef: false) == nil)
        #expect(PCodeGUIGuards.focusRefusal(FakeNode(role: "AXSecureTextField"), verifiedRef: true)?.code == .secureField)
    }

    @Test @MainActor func closeRefusesPIDsTheSessionDidNotLaunch() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = PCodeGUISandbox(display: PCodeVirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.enabled = true
        let session = sandbox.session("s", directory: "/tmp")
        let reply = await sandbox.perform("close", params: ["pid": NSNumber(value: getpid())], session: session)
        #expect(reply["code"] as? String == "not_allowed")
    }
}

struct PCodeGUISandboxLauncherTests {
    @Test func targetsResolveAndRefusalsHold() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gui-launch-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Dev.app")
        let vault = dir.appendingPathComponent("Vault.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = [app.standardizedFileURL.path: "com.example.dev", vault.standardizedFileURL.path: "com.1password.1password"]
        func resolve(_ target: String, simulator: Bool = false) -> Result<PCodeGUILauncher.Target, PCodeGUIRefusal> {
            PCodeGUILauncher.resolve(
                target, directory: dir.path, allowSimulator: simulator,
                locate: { $0 == PCodeGUIRefusals.simulatorBundleID ? URL(fileURLWithPath: "/Applications/Simulator.app") : nil },
                bundleID: { ids[$0.standardizedFileURL.path] })
        }
        if case .success(let target) = resolve("Dev.app") {
            #expect(target.kind == .bundle(app.standardizedFileURL))
        } else {
            Issue.record("relative .app path did not resolve")
        }
        if case .failure(let refusal) = resolve(vault.path) { #expect(refusal.code == .notAllowed) } else { Issue.record("password manager launched") }
        if case .failure(let refusal) = resolve("simulator") { #expect(refusal.code == .notAllowed) } else { Issue.record("simulator without toggle") }
        if case .success(let target) = resolve("simulator", simulator: true) { #expect(target.isSimulator) } else { Issue.record("simulator refused") }
        if case .failure(let refusal) = resolve("com.unknown.thing") { #expect(refusal.code == .badArgs) } else { Issue.record("unknown bundle id") }
        if case .failure(let refusal) = resolve("Missing.app") { #expect(refusal.code == .launchFailed) } else { Issue.record("missing app") }
    }

    @Test func keyNamesAndModifiersParse() {
        #expect(PCodeGUIInput.keyCode("Return") == 36)
        #expect(PCodeGUIInput.keyCode("ArrowLeft") == 123)
        #expect(PCodeGUIInput.keyCode("page_down") == 121)
        #expect(PCodeGUIInput.keyCode("f12") == 111)
        #expect(PCodeGUIInput.keyCode(" ") == 49)
        #expect(PCodeGUIInput.keyCode("nope") == nil)
        if case .success(let flags) = PCodeGUIInput.flags(["cmd", "Shift"]) {
            #expect(flags == [.maskCommand, .maskShift])
        } else {
            Issue.record("modifiers refused")
        }
        if case .success = PCodeGUIInput.flags(["hyper"]) { Issue.record("unknown modifier accepted") }
    }
}

struct PCodeTestDisplayTests {
    @Test func placementKeepsSizeAndLandsOnTheScreen() {
        let screen = NSRect(x: 3000, y: -1080, width: 1920, height: 1080)
        let placed = PCodeTestDisplay.placement(for: NSRect(x: 0, y: 0, width: 600, height: 400), on: screen)
        #expect(placed.size == NSSize(width: 600, height: 400))
        #expect(screen.contains(placed))
        let big = PCodeTestDisplay.placement(for: NSRect(x: 0, y: 0, width: 4000, height: 3000), on: screen, index: 5)
        #expect(screen.contains(big))
    }

    @Test @MainActor func orderOutWhileWaitingCancelsEarlierShowsOnlyForThatWindow() {
        let first = NSWindow(), second = NSWindow()
        var orders: [String] = []
        PCodeTestDisplay.withPendingOrders {
            PCodeTestDisplay.order(first) { orders.append("show first") }
            PCodeTestDisplay.order(second) { orders.append("show second") }
            PCodeTestDisplay.order(first, out: true) { orders.append("hide first") }
            #expect(orders == ["hide first"])
            return nil
        }
        #expect(orders == ["hide first", "show second"])
    }

    @Test @MainActor func shownWindowsLandOnTheVirtualDisplayWhenThereIsOne() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        PCodeTestDisplay.show(window)
        guard let screen = PCodeTestDisplay.screen else { return }  // CI without a display: as before
        #expect(screen.frame.intersects(window.frame))
        let id = PCodeVirtualDisplay.displayID(of: screen)
        #expect(!NSScreen.screens.filter { PCodeVirtualDisplay.displayID(of: $0) != id }.contains { $0.frame.intersects(window.frame) })
    }

    /// Windows ordered in by plain AppKit calls (as app code under test does) are moved
    /// too, and a child window keeps its offset from its parent.
    @Test @MainActor func plainlyOrderedWindowsAndTheirChildrenLandOnTheVirtualDisplay() {
        func make(_ rect: NSRect) -> NSWindow {
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let parent = make(NSRect(x: 0, y: 0, width: 300, height: 200))
        let child = make(NSRect(x: 40, y: 30, width: 100, height: 50))
        defer { child.close(); parent.close() }
        parent.addChildWindow(child, ordered: .above)
        child.orderFront(nil)
        parent.makeKeyAndOrderFront(nil)
        guard let screen = PCodeTestDisplay.screen else { return }  // CI without a display: as before
        #expect(screen.frame.intersects(parent.frame))
        #expect(screen.frame.intersects(child.frame))
        #expect(child.frame.minX - parent.frame.minX == 40)
        #expect(child.frame.minY - parent.frame.minY == 30)
    }

    @Test @MainActor func aLoneOrderFrontLandsOnTheVirtualDisplay() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        guard let screen = PCodeTestDisplay.screen else { return }  // CI without a display: as before
        #expect(screen.frame.contains(window.frame))
    }
}
