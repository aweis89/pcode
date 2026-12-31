import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

/// A fake accessibility element.
private final class FakeNode: GUIAXNode {
    let pid: pid_t
    let role: String
    var subrole = ""
    var title = ""
    var label = ""
    var value = ""
    var frame: CGRect
    var isEnabled = true
    var isFocused = false
    var children: [GUIAXNode] = []
    var isAlive = true
    var ownActions: [String] = []

    init(pid: pid_t = 100, role: String, title: String = "", frame: CGRect = .null) {
        self.pid = pid
        self.role = role
        self.title = title
        self.frame = frame
    }
}

private final class FakeBackend: VirtualDisplayBackend {
    var created = 0
    var fail: String?
    var placedAt: CGPoint?
    var physical: [CGRect] = [CGRect(x: 0, y: 0, width: 1512, height: 982)]

    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), VirtualDisplayError> {
        if let fail { return .failure(.init(description: fail)) }
        created += 1
        return .success((CGDirectDisplayID(900 + created), NSObject()))
    }

    func place(_ id: CGDirectDisplayID, at origin: CGPoint) { placedAt = origin }
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] { physical }
    func bounds(of id: CGDirectDisplayID) -> CGRect {
        CGRect(origin: placedAt ?? .zero, size: VirtualDisplay.size)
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
) -> GUIProcessInfo {
    GUIProcessInfo(parent: { parents[$0] }, bundleID: { bundles[$0] }, ownPID: own)
}

struct GUISandboxAllowlistTests {
    @Test func onlyLaunchedProcessesAndTheirChildrenAreAllowed() {
        var list = GUIAllowlist()
        list.admit(200)
        let table = processes(parents: [201: 200, 202: 201, 300: 50])
        #expect(list.allows(200, process: table))
        #expect(list.allows(202, process: table))  // grandchild, e.g. Electron under npm
        #expect(!list.allows(300, process: table))  // some other app
        #expect(!list.allows(0, process: table))
    }

    @Test func pcodeItselfAndPasswordManagersAreRefusedEvenIfAdmitted() {
        var list = GUIAllowlist()
        list.admit(10)
        list.admit(20)
        list.admit(30)
        let table = processes(bundles: [20: "com.1password.1password", 30: "com.apple.keychainaccess"], own: 10)
        #expect(!list.allows(10, process: table))
        #expect(!list.allows(20, process: table))
        #expect(!list.allows(30, process: table))
    }

    @Test func simulatorIsAllowedOnlyWhileAdmittedAndRemovedCleanly() {
        var list = GUIAllowlist()
        #expect(!list.allows(77, process: processes()))
        list.simulator = 77
        #expect(list.allows(77, process: processes()))
        list.remove(77)
        #expect(list.isEmpty)
    }

    @Test func parentCyclesTerminate() {
        var list = GUIAllowlist()
        list.admit(5)
        #expect(!list.allows(40, process: processes(parents: [40: 41, 41: 40])))
    }

    @Test func refusedBundlesMatchPrefixesAndExactIDs() {
        #expect(GUIRefusals.isRefused(bundleID: "com.bitwarden.desktop"))
        #expect(GUIRefusals.isRefused(bundleID: "COM.APPLE.PASSWORDS"))
        #expect(!GUIRefusals.isRefused(bundleID: "com.apple.Passwordsmith"))
        #expect(!GUIRefusals.isRefused(bundleID: "com.example.devapp"))
        #expect(!GUIRefusals.isRefused(bundleID: nil))
    }
}

struct GUISandboxGeometryTests {
    let display = CGRect(x: 1512, y: 982, width: 1920, height: 1080)

    @Test func aStrayPointerGoesBackToTheClosestScreen() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let monitor = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        let back = VirtualDisplayGeometry.nearest(to: CGPoint(x: 1600, y: 1000), on: [monitor, laptop])
        #expect(back.map(laptop.insetBy(dx: 4, dy: 4).contains) == true)
        #expect(VirtualDisplayGeometry.nearest(to: .zero, on: []) == nil)
    }

    @Test func aSecondSessionsWindowGoesBesideTheFirsts() {
        let display = CGRect(x: 1512, y: 982, width: 1920, height: 1080)
        let phone = CGRect(x: 0, y: 0, width: 289, height: 650)
        let first = VirtualDisplayGeometry.placement(for: phone, on: display)
        let second = VirtualDisplayGeometry.placement(for: phone, on: display, taken: [first])
        let third = VirtualDisplayGeometry.placement(for: phone, on: display, taken: [first, second])
        #expect(first.origin == CGPoint(x: 1536, y: 1006))
        #expect(!second.intersects(first) && !third.intersects(first) && !third.intersects(second))
        #expect([first, second, third].allSatisfy { display.contains($0) && $0.size == phone.size })
        // No room beside it, or one already on the display: as before.
        let wide = CGRect(x: 0, y: 0, width: 1700, height: 900)
        #expect(VirtualDisplayGeometry.placement(for: wide, on: display, taken: [first]).minX == 1536)
        #expect(VirtualDisplayGeometry.placement(for: first, on: display, taken: [first]) == first)
    }

    @Test func displaySitsDiagonallyOffTheUnionOfPhysicalDisplays() {
        let origin = VirtualDisplayGeometry.diagonalOrigin(beside: [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: -1920, y: -200, width: 1920, height: 1080),
        ])
        #expect(origin == CGPoint(x: 1512, y: 982))
        #expect(VirtualDisplayGeometry.diagonalOrigin(beside: []) == .zero)
    }

    @Test func agentPointsScaleOntoTheDisplay() throws {
        let corner = try #require(VirtualDisplayGeometry.global(fromAgent: .zero, display: display))
        #expect(corner.x >= display.minX && corner.y >= display.minY)
        let middle = try #require(VirtualDisplayGeometry.global(fromAgent: CGPoint(x: 720, y: 405), display: display))
        #expect(middle == CGPoint(x: display.midX, y: display.midY))
    }

    @Test func pointsOutsideTheAgentSpaceAreRefused() {
        for point in [CGPoint(x: -1, y: 10), CGPoint(x: 1440, y: 10), CGPoint(x: 10, y: 810),
                      CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: CGFloat.infinity, y: 0)] {
            #expect(VirtualDisplayGeometry.global(fromAgent: point, display: display) == nil)
        }
    }

    @Test func clampingKeepsEveryPointStrictlyOnTheDisplay() {
        let far = VirtualDisplayGeometry.clamp(CGPoint(x: -5000, y: 99999), to: display)
        #expect(display.contains(far))
        let edge = VirtualDisplayGeometry.global(fromAgent: CGPoint(x: 1439.99, y: 809.99), display: display)
        #expect(edge.map(display.contains) == true)
    }

    @Test func guardsRefuseBadPointsAndForeignWindows() {
        if case .success = GUIGuards.point(x: 2000, y: 10, display: display) { Issue.record("accepted off-display point") }
        if case .success = GUIGuards.point(x: "a", y: 10, display: display) { Issue.record("accepted non-number") }
        let point = CGPoint(x: 1600, y: 1000)
        let windows: [(pid: pid_t, frame: CGRect)] = [(9, CGRect(x: 1550, y: 990, width: 100, height: 100)),
                                                     (5, CGRect(x: 1512, y: 982, width: 800, height: 600))]
        // The frontmost window at the point is someone else's: refused, not passed through.
        if case .failure(let refusal) = GUIGuards.owner(at: point, windows: windows, allows: { $0 == 5 }) {
            #expect(refusal.code == .notAllowed)
        } else {
            Issue.record("clicked through to a foreign window")
        }
        if case .success(let pid) = GUIGuards.owner(at: point, windows: Array(windows.dropFirst()), allows: { $0 == 5 }) {
            #expect(pid == 5)
        } else {
            Issue.record("refused an allowed window")
        }
    }

    @Test func windowPlacementFitsTheDisplay() {
        let onIt = CGRect(x: 1600, y: 1000, width: 400, height: 300)
        #expect(VirtualDisplayGeometry.placement(for: onIt, on: display) == onIt)
        let huge = VirtualDisplayGeometry.placement(for: CGRect(x: 0, y: 0, width: 5000, height: 4000), on: display, index: 3)
        #expect(display.contains(huge))
    }
}

struct GUISandboxTreeTests {
    let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test @MainActor func secureFieldValuesAreRedactedAndTypingIsRefused() {
        let field = FakeNode(role: "AXSecureTextField", frame: CGRect(x: 10, y: 10, width: 200, height: 20))
        field.value = "hunter2"
        let subroled = FakeNode(role: "AXTextField", frame: CGRect(x: 10, y: 40, width: 200, height: 20))
        subroled.subrole = "AXSecureTextField"
        subroled.value = "s3cret"
        let window = FakeNode(role: "AXWindow", title: "Login", frame: display)
        window.children = [field, subroled]
        let tree = GUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 50)
        #expect(!tree.text.contains("hunter2"))
        #expect(!tree.text.contains("s3cret"))
        #expect(tree.text.contains("value=[REDACTED]"))
        #expect(GUIGuards.typingRefusal(field)?.code == .secureField)
        #expect(GUIGuards.typingRefusal(subroled)?.code == .secureField)
        #expect(GUIGuards.typingRefusal(FakeNode(role: "AXTextField")) == nil)
    }

    @Test func linesCarryRefsAgentBoundsAndState() {
        let button = FakeNode(role: "AXButton", title: "Save", frame: CGRect(x: 960, y: 540, width: 160, height: 48))
        button.isEnabled = false
        button.isFocused = true
        let line = GUIAXTree.line(ref: "@g1", node: button, display: display)
        #expect(line == "@g1 AXButton \"Save\" [720,405 120x36] disabled focused")
    }

    /// A message is a group and its text, and both offer the same things.
    @Test func anElementsOwnActionsAreListedOnce() {
        let text = FakeNode(role: "AXTextArea", frame: CGRect(x: 10, y: 10, width: 200, height: 20))
        text.ownActions = ["Reply…", "Copy"]
        let bubble = FakeNode(role: "AXGroup", title: "Hello", frame: text.frame)
        bubble.ownActions = text.ownActions
        bubble.children = [text]
        let window = FakeNode(role: "AXWindow", title: "Chat", frame: display)
        window.children = [bubble]
        let lines = GUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 50).lines
        #expect(lines.map { $0.contains("actions=") } == [false, true, false])
        #expect(lines[1].hasSuffix("actions=\"Reply…\",\"Copy\""))
    }

    @Test func aSubmenuIsListedOnceItIsOpen() {
        let item = FakeNode(role: "AXMenuItem", title: "Bold")
        let submenu = FakeNode(role: "AXMenu")
        submenu.children = [item]
        let font = FakeNode(role: "AXMenuItem", title: "Font", frame: CGRect(x: 10, y: 10, width: 100, height: 20))
        font.children = [submenu]
        let tree = { GUIAXTree.build(windows: [font], display: self.display, query: nil, maxNodes: 50).text }
        #expect(!tree().contains("Bold"))
        submenu.frame = CGRect(x: 110, y: 10, width: 100, height: 20)
        #expect(tree().contains("Bold"))
    }

    @Test func anActionIsFoundByWhatItIsCalled() {
        let reply = "Name:Reply…\nTarget:0x0\nSelector:(null)", copy = "Name:Copy\nTarget:0x0\nSelector:(null)"
        let actions = ["AXPress", "AXShowMenu", reply, copy]
        #expect(actions.compactMap(AXElement.ownName) == ["Reply…", "Copy"])
        #expect(AXElement.action(named: "Reply…", in: actions) == reply)
        #expect(AXElement.action(named: "reply", in: actions) == reply)
        #expect(AXElement.action(named: "Rep", in: actions) == nil)
        #expect(AXElement.action(named: "AXPress", in: actions) == nil)
    }

    /// Messages adds a pressed conversation to the selection instead of opening it.
    @Test @MainActor func aRowSelectedBesideAnotherIsNoticed() {
        let rows = (1...3).map { AXElement(AXUIElementCreateApplication(pid_t(4_000_000 + $0)), pid: 1) }
        #expect(GUIGuards.added(rows[0], to: rows[1], in: [rows[1], rows[0]]))
        #expect(!GUIGuards.added(rows[0], to: rows[1], in: [rows[0]]))
        #expect(!GUIGuards.added(rows[0], to: rows[1], in: [rows[1]]))
        #expect(!GUIGuards.added(rows[0], to: rows[1], in: [rows[1], rows[2]]))
    }

    @Test func textThatWentMissingIsNoticed() {
        #expect(GUIGuards.holds("Old text. Here’s what it looks like — nice…", typed: "here's what it looks like -- nice..."))
        #expect(!GUIGuards.holds("and looks like after", typed: "Here's what Surf & Sand looks like after"))
        #expect(!GUIGuards.holds("", typed: "hi"))
    }

    @Test @MainActor func pastingGivesTheClipboardBack() throws {
        let board = NSPasteboard(name: .init("pcode-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let file = URL(fileURLWithPath: "/etc/hosts") as NSURL
        board.clearContents()
        board.setString("mine", forType: .string)
        let clipboard = try #require(GUIClipboard(board))
        #expect(clipboard.lend([file]))
        #expect(board.string(forType: .fileURL) != nil)
        clipboard.giveBack()
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: .fileURL) == nil)

        let another = try #require(GUIClipboard(board))
        #expect(another.lend([file]))
        board.clearContents()
        board.setString("copied meanwhile", forType: .string)
        another.giveBack()
        #expect(board.string(forType: .string) == "copied meanwhile")
    }

    @Test func treeIsBoundedAndSaysSo() {
        let window = FakeNode(role: "AXWindow", title: "Main", frame: display)
        window.children = (0..<50).map { FakeNode(role: "AXButton", title: "B\($0)", frame: CGRect(x: 10, y: 10, width: 10, height: 10)) }
        let tree = GUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 10)
        #expect(tree.refs.count == 10)
        // The next tree's refs are all new: an old one is refused, not taken for something else.
        let next = GUIAXTree.build(
            roots: [.init(node: window, clip: display)], display: display, query: nil, maxNodes: 10, refsGiven: tree.refs.count)
        #expect(next.refs["@g11"] != nil && Set(next.refs.keys).isDisjoint(with: tree.refs.keys))
        #expect(tree.truncated)
        #expect(tree.lines.last?.contains("truncated") == true)
    }

    @Test func aStalledAppOnlyHoldsUpTheTreeForSoLong() {
        let window = FakeNode(role: "AXWindow", title: "Main", frame: display)
        window.children = (0..<50).map { FakeNode(role: "AXButton", title: "B\($0)", frame: CGRect(x: 10, y: 10, width: 10, height: 10)) }
        let tree = GUIAXTree.build(roots: [.init(node: window, clip: display)], display: display, query: nil, maxNodes: 100, within: -1)
        #expect(tree.truncated && tree.refs.isEmpty && tree.text.contains("answering slowly"))
    }

    @Test func untitledContainersAndOffDisplayElementsAreSkipped() {
        let group = FakeNode(role: "AXGroup")
        let inside = FakeNode(role: "AXButton", title: "OK", frame: CGRect(x: 5, y: 5, width: 20, height: 20))
        group.children = [inside]
        let offscreen = FakeNode(role: "AXButton", title: "Elsewhere", frame: CGRect(x: -900, y: 0, width: 50, height: 20))
        let window = FakeNode(role: "AXWindow", title: "W", frame: display)
        window.children = [group, offscreen]
        let tree = GUIAXTree.build(windows: [window], display: display, query: nil, maxNodes: 20)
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
        let tree = GUIAXTree.build(windows: [window], display: display, query: "needle", maxNodes: 20)
        #expect(tree.refs.count == 1)
        #expect(tree.text.contains("Needle finder"))
    }

    @Test @MainActor func typingIsRefusedWhileAnotherFieldHasTheKeyboard() {
        let name = FakeNode(role: "AXTextField", frame: CGRect(x: 10, y: 10, width: 200, height: 24))
        let email = FakeNode(role: "AXTextField", frame: CGRect(x: 10, y: 50, width: 200, height: 24))
        let editor = FakeNode(role: "AXTextArea", frame: CGRect(x: 12, y: 12, width: 196, height: 20))
        let button = FakeNode(role: "AXButton", frame: CGRect(x: 10, y: 90, width: 80, height: 24))
        #expect(GUIGuards.isElsewhere(email, named: name))
        // The field's own editor, something that takes no text, and no answer are all let through.
        #expect(!GUIGuards.isElsewhere(editor, named: name))
        #expect(!GUIGuards.isElsewhere(button, named: name))
        #expect(!GUIGuards.isElsewhere(nil, named: name))
        name.isFocused = true
        #expect(!GUIGuards.isElsewhere(email, named: name))
    }

    @Test @MainActor func staleAndForeignRefsAreRefused() {
        let mine = FakeNode(pid: 100, role: "AXButton")
        let theirs = FakeNode(pid: 999, role: "AXButton")
        let gone = FakeNode(pid: 100, role: "AXButton")
        gone.isAlive = false
        let refs: [String: GUIAXNode] = ["@g1": mine, "@g2": theirs, "@g3": gone]
        let allows: (pid_t) -> Bool = { $0 == 100 }
        func code(_ ref: String) -> GUISandbox.Code? {
            if case .failure(let refusal) = GUIGuards.node(for: ref, refs: refs, allows: allows) { return refusal.code }
            return nil
        }
        #expect(code("@g1") == nil)
        #expect(code("g1") == nil)
        #expect(code("@g2") == .notAllowed)
        #expect(code("@g3") == .staleRef)
        #expect(code("@g9") == .staleRef)
    }
}

struct GUISandboxLifecycleTests {
    @Test @MainActor func displayIsCreatedOnceAndDestroyedWhenTheLastHolderLeaves() {
        let backend = FakeBackend()
        let display = VirtualDisplay(backend: backend)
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
        let display = VirtualDisplay(backend: backend, linger: 600)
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
        let display = VirtualDisplay(backend: backend, linger: 600)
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
        let display = VirtualDisplay(backend: backend)
        #expect(display.acquire("tests", providerWait: 1) == .success(55))
        #expect(backend.providerRequests == 1)
        #expect(backend.created == 0)
        display.teardown()

        // No provider running: fall back to making one, under the cross-process lock.
        let alone = FakeBackend()
        let fallback = VirtualDisplay(backend: alone)
        guard case .success = fallback.acquire("tests", providerWait: 1) else { Issue.record("no display"); return }
        #expect(alone.created == 1)
        #expect(alone.locked == 1)
        fallback.teardown()
    }

    @Test @MainActor func ownedDisplayLingersForTheNextHolder() {
        let backend = FakeBackend()
        let display = VirtualDisplay(backend: backend, linger: 600)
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
        let display = VirtualDisplay(backend: backend, linger: 600)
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
        let display = VirtualDisplay(backend: FakeBackend())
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
        let display = VirtualDisplay(backend: backend)
        #expect(display.acquire("a") == .failure(.init(description: "nope")))
        #expect(display.state == .unavailable("nope"))
        backend.fail = nil
        #expect(display.isActive == false)
        if case .failure = display.acquire("a") { Issue.record("did not retry") }
        display.teardown()
    }

    @Test @MainActor func systemTeardownResetsState() {
        let display = VirtualDisplay(backend: FakeBackend())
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
        let display = VirtualDisplay(backend: FakeBackend())
        let sandbox = GUISandbox(display: display)
        sandbox.isLocked = { false }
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
        let display = VirtualDisplay(backend: FakeBackend(), linger: 600)
        defer { display.teardown() }
        let sandbox = GUISandbox(display: display, defaults: suite)
        sandbox.isLocked = { false }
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

    @Test @MainActor func aSessionsUseFollowsItsAppsAndWhoHasThem() {
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()))
        sandbox.isLocked = { false }
        var seen: [GUISandboxUse?] = []
        let watch = sandbox.use(by: "s").sink { seen.append($0) }
        defer { watch.cancel() }
        let session = sandbox.session("s", directory: "/tmp")
        sandbox.session("other", directory: "/tmp").admit(.max, name: "Theirs")
        #expect(seen == [nil])  // Asked for, but nothing is open.
        session.admit(.max, name: "Timer")
        session.paused = true
        #expect(seen == [nil, .init(apps: ["Timer"], isUsers: false), .init(apps: ["Timer"], isUsers: true)])
        #expect(seen.last??.help == "Using the GUI Sandbox: Timer (you have control)")
        session.forget(.max)
        #expect(seen.last == .some(nil))
        // A session that ends takes its mark along, and one that starts over gets its own.
        session.admit(.max, name: "Timer")
        sandbox.endSession("s")
        #expect(seen.last == .some(nil))
        sandbox.session("s", directory: "/tmp").admit(.max, name: "Notes")
        #expect(seen.last??.apps == ["Notes"])
        sandbox.closeAll()
    }

    @Test @MainActor func theHostHearsWhoHasTheApps() {
        let session = GUISandboxSession(id: "s", directory: "/tmp")
        var heard: [GUISandboxSession.UserControl] = []
        session.onUserControl = { heard.append($0) }
        session.admit(.max, name: "app")
        session.userActed()
        session.userActed()  // Still the same visit.
        session.paused = true
        session.paused = true
        #expect(heard == [.used, .taken])
        // The last app going takes Hand Back with it: nobody could end the wait.
        session.takenOver = true
        session.forget(.max)
        #expect(!session.paused && !session.takenOver && heard == [.used, .taken, .closed])
        session.paused = true
        session.paused = false
        #expect(heard.suffix(2) == [.taken, .released])
    }

    @Test @MainActor func aLockedMacIsSaidToBeLocked() async throws {
        let sandbox = sandboxMissing(.accessibility)
        sandbox.isGranted = { _ in true }
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        sandbox.isLocked = { true }
        for action in ["launch", "tree", "screenshot", "type"] {
            #expect(await sandbox.perform(action, params: [:], session: session)["code"] as? String == "locked", "\(action)")
        }
        #expect(await sandbox.perform("status", params: [:], session: session)["ok"] as? Bool == true)
    }

    @Test @MainActor func whatTheUserDidMustBeLookedAtBeforeActing() async throws {
        let sandbox = sandboxMissing(.accessibility)
        sandbox.isGranted = { _ in true }
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        try #require(try? sandbox.display.acquire("test").get())
        // They are done, but the agent's next click was decided before they started.
        session.paused = true
        session.paused = false
        for input in ["click", "perform", "type", "paste", "press", "scroll"] {
            let refused = await sandbox.perform(input, params: ["key": "nope"], session: session)
            #expect(refused["code"] as? String == "paused", "\(input)")
        }
        let tree = await sandbox.perform("tree", params: [:], session: session)
        #expect(tree["ok"] as? Bool == true && !session.needsLook)
        // Let through now: only the key itself is refused.
        let next = await sandbox.perform("press", params: ["key": "nope"], session: session)
        #expect(next["code"] as? String == "bad_args")
    }

    /// Catalyst apps in the background ignore a click that says it is the first.
    @Test func onlyAFirstClickIsRenumbered() {
        let content = CGRect(x: 100, y: 50, width: 400, height: 300)
        let window = GUIWindow(id: 1, pid: 1, frame: content)
        let first = GUIInput.press(1, on: .uiKit(content, window))
        #expect(first.state == 3 && first.before.map(\.type) == [.leftMouseUp, .leftMouseDown, .leftMouseUp])
        // A button under the extra click must not be pressed by it.
        #expect(content.contains(first.before[1].at) && !content.contains(first.before[2].at))
        for (count, part) in [(2, GUIInput.Part?.some(.uiKit(content, window))), (3, .uiKit(content, window)), (1, .appKit), (1, nil), (2, nil)] {
            let press = GUIInput.press(count, on: part)
            #expect(press.before.isEmpty && press.state == Int64(count))
        }
    }

    @Test func theAgentsClicksIgnoreTheKeysTheUserHolds() throws {
        let event = try #require(GUIInput.mouse(.leftMouseDown, at: .zero, button: .left, pid: .max))
        #expect(event.flags.rawValue == 0)
    }

    @Test @MainActor func disabledSandboxRefusesEverythingButStatus() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .off
        let session = sandbox.session("s", directory: "/tmp")
        let status = await sandbox.perform("status", params: [:], session: session)
        #expect(status["ok"] as? Bool == true)
        #expect(status["enabled"] as? Bool == false)
        let refused = await sandbox.perform("click", params: ["x": 1, "y": 1], session: session)
        #expect(refused["code"] as? String == "disabled")
    }

    @Test @MainActor func declinedActivationSticksForTheSession() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .ask
        let session = sandbox.session("s", directory: "/tmp")
        var asked = 0
        session.requestActivation = { decide in asked += 1; decide(false) }
        let first = await sandbox.perform("tree", params: [:], session: session)
        let second = await sandbox.perform("tree", params: [:], session: session)
        #expect(first["code"] as? String == "declined")
        #expect(second["code"] as? String == "declined")
        #expect(asked == 1)
    }

    @Test @MainActor func accessAsksByDefaultAndKeepsAnOldExplicitOff() {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        func access() -> GUISandbox.Access {
            GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite).access
        }
        #expect(access() == .ask)
        suite.set(true, forKey: GUISandbox.legacyEnabledKey)
        #expect(access() == .ask)
        suite.set(false, forKey: GUISandbox.legacyEnabledKey)
        #expect(access() == .off)
        GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite).access = .allow
        #expect(access() == .allow)
    }

    @Test @MainActor func allowingWithoutAskingNeverPromptsEvenAfterADecline() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        let session = sandbox.session("s", directory: "/tmp")
        var asked = 0
        session.requestActivation = { decide in asked += 1; decide(false) }
        _ = await sandbox.perform("tree", params: [:], session: session)
        #expect(asked == 1)
        sandbox.access = .allow
        // Past the approval: what's refused next (a permission, or no app yet) depends on the Mac.
        let reply = await sandbox.perform("tree", params: [:], session: session)
        #expect(["permission", "no_app"].contains(reply["code"] as? String))
        #expect(asked == 1)
    }

    @Test(arguments: [(GUISandbox.Access.allow, true), (.off, nil)] as [(GUISandbox.Access, Bool?)])
    @MainActor func changingTheSettingSettlesAShowingPrompt(
        access: GUISandbox.Access, expected: Bool?
    ) async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        let session = sandbox.session("s", directory: "/tmp")
        var settled: [Bool?] = []
        session.requestActivation = { [weak session] decide in
            session?.settlePrompt = { settled.append($0); decide($0) }
        }
        async let reply = sandbox.perform("tree", params: [:], session: session)
        for _ in 0..<50 where session.activationWaiters.isEmpty { await Task.yield() }
        sandbox.access = access
        let code = await reply["code"] as? String
        #expect(settled == [expected])
        #expect(access == .off ? code == "disabled" : ["permission", "no_app"].contains(code))
    }

    @Test @MainActor func concurrentActionsShareOnePromptAndADismissalIsNotADecline() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .ask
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

    @MainActor private func sandboxMissing(_ missing: GUISandboxPermission) -> GUISandbox {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .allow
        sandbox.isGranted = { $0 != missing }
        sandbox.openSettings = { _ in }
        sandbox.grantPoll = .milliseconds(1)
        return sandbox
    }

    /// A session with an app running: a plain executable, so only full access covers it.
    @MainActor private func running(_ sandbox: GUISandbox) throws -> GUISandboxSession {
        let session = sandbox.session("s", directory: "/tmp")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        session.processes[process.processIdentifier] = process
        session.admit(process.processIdentifier, name: "sleep")
        return session
    }

    @Test @MainActor func aLaunchAsksForItsOwnAppOnly() async {
        guard #available(macOS 27.3, *) else { return }  // All or nothing before.
        let sandbox = sandboxMissing(.accessibility)
        sandbox.isGranted = { _ in false }
        let session = sandbox.session("s", directory: "/tmp")
        var asked: [GUISandboxPermission] = []
        session.requestPermission = { permission, decide in asked.append(permission); decide(false) }
        for _ in 0..<2 {
            let reply = await sandbox.perform("launch", params: ["target": "com.apple.TextEdit"], session: session)
            #expect(reply["code"] as? String == "permission")
        }
        // "Not Now" for one app says nothing about another.
        _ = await sandbox.perform("launch", params: ["target": "com.apple.calculator"], session: session)
        #expect(asked.map { if case .app(let id, _) = $0 { id } else { "" } } == ["com.apple.TextEdit", "com.apple.calculator"])
    }

    @Test @MainActor func withoutFullAccessOnlyPostedInputIsRefused() async {
        let session = GUISandboxSession(id: "s", directory: "/tmp")
        session.admit(4_000_000, name: "Gone")
        let target = GUIActionTarget(
            session: session, displayID: 0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), posts: false)
        let reply = await target.press(["key": "tab"])
        #expect(reply["needs_input"] as? Bool == true)
        #expect(reply["code"] as? String == "permission")
        #expect(reply["permission"] as? String == "accessibility")
    }

    @Test @MainActor func anActionGoesOnOnceItsPermissionIsGranted() async throws {
        let sandbox = sandboxMissing(.accessibility)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var opened: [GUISandboxPermission] = []
        sandbox.openSettings = { opened.append($0); sandbox.isGranted = { _ in true } }
        session.requestPermission = { _, decide in decide(true) }
        let reply = await sandbox.perform("tree", params: [:], session: session)
        #expect(opened == [.accessibility])
        #expect(reply["code"] as? String == "no_display")  // Past the permission.
    }

    @Test @MainActor func notNowIsNotAskedAgainButADismissalIs() async throws {
        let sandbox = sandboxMissing(.accessibility)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var asked = 0
        var answer: Bool?
        session.requestPermission = { _, decide in asked += 1; decide(answer) }
        for next in [nil, false, false] as [Bool?] {
            answer = next
            let reply = await sandbox.perform("tree", params: [:], session: session)
            #expect(reply["code"] as? String == "permission")
            #expect(reply["pane"] as? String == GUISandboxPermission.accessibility.paneTitle)
        }
        #expect(asked == 2)
    }

    @Test @MainActor func waitingForAGrantTimesOut() async throws {
        let sandbox = sandboxMissing(.accessibility)
        sandbox.grantTimeout = .milliseconds(5)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        session.requestPermission = { _, decide in decide(true) }
        #expect(await sandbox.perform("tree", params: [:], session: session)["code"] as? String == "permission")
    }

    @Test @MainActor func pickingChooseAppsEndsTheWait() async throws {
        let sandbox = sandboxMissing(.accessibility)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var checks = 0
        sandbox.isLimitedToChosenApps = { _ in checks += 1; return checks > 2 }
        session.requestPermission = { _, decide in decide(true) }
        // The default timeout is minutes, so returning at all means the wait ended early.
        #expect(await sandbox.perform("tree", params: [:], session: session)["code"] as? String == "permission")
        #expect(checks == 3)
    }

    @Test func stepsExplainChosenAppsAndOlderBuilds() {
        #expect(GUISandboxPermission.accessibility.steps(limited: true).contains("only chosen apps"))
        #expect(GUISandboxPermission.app(bundleID: "x", name: "Demo").steps(limited: true).contains("add Demo"))
        #expect(GUISandboxPermission.screenRecording.steps(limited: false).contains(Bundle.main.bundlePath))
    }

    /// Its grant shows only after a relaunch, so waiting would always time out.
    @Test @MainActor func screenRecordingOpensSettingsWithoutWaiting() async throws {
        let sandbox = sandboxMissing(.screenRecording)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var opened = 0
        sandbox.openSettings = { _ in opened += 1 }
        session.requestPermission = { _, decide in decide(true) }
        for _ in 0..<2 {
            let reply = await sandbox.perform("screenshot", params: [:], session: session)
            #expect(reply["permission"] as? String == "screen_recording")
        }
        #expect(opened == 1)
    }

    @Test @MainActor func stoppingTheTurnAbandonsTheWait() async throws {
        let sandbox = sandboxMissing(.accessibility)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var running = true
        session.isTurnRunning = { running }
        session.requestPermission = { _, decide in
            decide(true)
            // Stopped, and granted before the next poll: the action must still not run.
            running = false
            Task { @MainActor in sandbox.isGranted = { _ in true } }
        }
        #expect(await sandbox.perform("tree", params: [:], session: session)["code"] as? String == "permission")
        #expect(!session.askingPermission)
    }

    @Test @MainActor func turningTheSandboxOffTakesThePermissionPromptDown() async throws {
        let sandbox = sandboxMissing(.accessibility)
        let session = try running(sandbox)
        defer { sandbox.endSession("s") }
        var settled = 0
        session.requestPermission = { [weak session] _, _ in session?.settlePrompt = { _ in settled += 1 } }
        async let reply = sandbox.perform("tree", params: [:], session: session)
        for _ in 0..<50 where !session.askingPermission { await Task.yield() }
        sandbox.access = .off
        #expect(await reply["code"] as? String == "disabled")
        #expect(settled == 1)
    }

    @Test @MainActor func endingASessionReleasesWaitersOnItsPrompt() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .ask
        let session = sandbox.session("s", directory: "/tmp")
        session.requestActivation = { _ in }  // Never answered.
        async let reply = sandbox.perform("tree", params: [:], session: session)
        for _ in 0..<50 where session.activationWaiters.isEmpty { await Task.yield() }
        sandbox.endSession("s")
        #expect(await reply["code"] as? String == "unanswered")
    }

    @Test @MainActor func unreadableFocusRefusesTextUnlessARefWasChecked() {
        #expect(GUIGuards.focusRefusal(nil, verifiedRef: false)?.code == .secureField)
        #expect(GUIGuards.focusRefusal(nil, verifiedRef: true) == nil)
        #expect(GUIGuards.focusRefusal(FakeNode(role: "AXTextField"), verifiedRef: false) == nil)
        #expect(GUIGuards.focusRefusal(FakeNode(role: "AXSecureTextField"), verifiedRef: true)?.code == .secureField)
    }

    @Test @MainActor func closeRefusesPIDsTheSessionDidNotLaunch() async {
        let suite = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
        let sandbox = GUISandbox(display: VirtualDisplay(backend: FakeBackend()), defaults: suite)
        sandbox.isLocked = { false }
        sandbox.access = .ask
        let session = sandbox.session("s", directory: "/tmp")
        let reply = await sandbox.perform("close", params: ["pid": NSNumber(value: getpid())], session: session)
        #expect(reply["code"] as? String == "not_allowed")
    }
}

struct GUISandboxLauncherTests {
    @Test func targetsResolveAndRefusalsHold() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gui-launch-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Dev.app")
        let vault = dir.appendingPathComponent("Vault.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = [app.standardizedFileURL.path: "com.example.dev", vault.standardizedFileURL.path: "com.1password.1password"]
        func resolve(_ target: String, simulator: Bool = false) -> Result<GUILauncher.Target, GUIRefusal> {
            GUILauncher.resolve(
                target, directory: dir.path, allowSimulator: simulator,
                locate: { $0 == GUIRefusals.simulatorBundleID ? URL(fileURLWithPath: "/Applications/Simulator.app") : nil },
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

        // Xcode 27 has Device Hub instead. However it is named, it needs the same toggle.
        let hubApp = dir.appendingPathComponent("DeviceHub.app"), binary = hubApp.appendingPathComponent("Contents/MacOS/DeviceHub")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        func hub(_ target: String, simulator: Bool, installed: Bool = true) -> Result<GUILauncher.Target, GUIRefusal> {
            GUILauncher.resolve(
                target, directory: dir.path, allowSimulator: simulator,
                locate: { installed && $0 == GUIRefusals.deviceHubBundleID ? hubApp : nil },
                bundleID: { $0.lastPathComponent == "DeviceHub.app" ? GUIRefusals.deviceHubBundleID : nil })
        }
        for name in ["simulator", "com.apple.dt.Devices", "DeviceHub.app", hubApp.path, binary.path] {
            if case .failure(let refusal) = hub(name, simulator: false) { #expect(refusal.code == .notAllowed) } else { Issue.record("\(name) without toggle") }
            if case .success(let target) = hub(name, simulator: true) { #expect(target.kind == .deviceHub(hubApp) && target.isSimulator) } else { Issue.record("\(name) refused") }
        }
        if case .failure(let refusal) = hub("simulator", simulator: true, installed: false) {
            #expect(refusal.code == .launchFailed && refusal.message.contains("Device Hub"))
        } else { Issue.record("no simulator app at all") }
        if case .failure(let refusal) = resolve("com.unknown.thing") { #expect(refusal.code == .badArgs) } else { Issue.record("unknown bundle id") }
        if case .failure(let refusal) = resolve("Missing.app") { #expect(refusal.code == .launchFailed) } else { Issue.record("missing app") }
    }

    @Test func anAppThatNeverRanIsNotLaunched() throws {
        #expect(throws: GUILauncher.NotRunning.self) { try GUILauncher.checkStarted(pid: -1, exited: false) }
        #expect(throws: GUILauncher.NotRunning.self) { try GUILauncher.checkStarted(pid: 42, exited: true) }
        try GUILauncher.checkStarted(pid: 42, exited: false)
    }

    @Test func keyNamesAndModifiersParse() {
        #expect(GUIInput.keyCode("Return") == 36)
        #expect(GUIInput.keyCode("ArrowLeft") == 123)
        #expect(GUIInput.keyCode("page_down") == 121)
        #expect(GUIInput.keyCode("f12") == 111)
        #expect(GUIInput.keyCode(" ") == 49)
        #expect(GUIInput.keyCode("nope") == nil)
        if case .success(let flags) = GUIInput.flags(["cmd", "Shift"]) {
            #expect(flags == [.maskCommand, .maskShift])
        } else {
            Issue.record("modifiers refused")
        }
        if case .success = GUIInput.flags(["hyper"]) { Issue.record("unknown modifier accepted") }
    }
}

struct TestDisplayTests {
    @Test func placementKeepsSizeAndLandsOnTheScreen() {
        let screen = NSRect(x: 3000, y: -1080, width: 1920, height: 1080)
        let placed = TestDisplay.placement(for: NSRect(x: 0, y: 0, width: 600, height: 400), on: screen)
        #expect(placed.size == NSSize(width: 600, height: 400))
        #expect(screen.contains(placed))
        let big = TestDisplay.placement(for: NSRect(x: 0, y: 0, width: 4000, height: 3000), on: screen, index: 5)
        #expect(screen.contains(big))
    }

    @Test @MainActor func orderOutWhileWaitingCancelsEarlierShowsOnlyForThatWindow() {
        let first = NSWindow(), second = NSWindow()
        var orders: [String] = []
        TestDisplay.withPendingOrders {
            TestDisplay.order(first) { orders.append("show first") }
            TestDisplay.order(second) { orders.append("show second") }
            TestDisplay.order(first, out: true) { orders.append("hide first") }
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
        TestDisplay.show(window)
        guard let screen = TestDisplay.screen else { return }  // CI without a display: as before
        #expect(screen.frame.intersects(window.frame))
        let id = VirtualDisplay.displayID(of: screen)
        #expect(!NSScreen.screens.filter { VirtualDisplay.displayID(of: $0) != id }.contains { $0.frame.intersects(window.frame) })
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
        guard let screen = TestDisplay.screen else { return }  // CI without a display: as before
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
        guard let screen = TestDisplay.screen else { return }  // CI without a display: as before
        #expect(screen.frame.contains(window.frame))
    }
}

@MainActor
struct GUISandboxViewsTests {
    @Test func stageBorderFollowsAgentActiveUserDrivingAndTakeOver() {
        #expect(GUISandboxStageBorderState.resolve(
            takenOver: false, paused: false, userDriving: false, agentActive: false)
            == .init(held: false, agentActive: false))
        #expect(GUISandboxStageBorderState.resolve(
            takenOver: false, paused: false, userDriving: false, agentActive: true)
            == .init(held: false, agentActive: true))
        #expect(GUISandboxStageBorderState.resolve(
            takenOver: false, paused: false, userDriving: true, agentActive: true)
            == .init(held: false, agentActive: false))
        #expect(GUISandboxStageBorderState.resolve(
            takenOver: false, paused: true, userDriving: false, agentActive: true)
            == .init(held: true, agentActive: true))
        #expect(GUISandboxStageBorderState.resolve(
            takenOver: true, paused: true, userDriving: false, agentActive: true)
            == .init(held: false, agentActive: false))
    }

    @Test func toolbarLayoutAdaptsAtNarrowInspectorWidths() {
        let wide = GUISandboxToolbarLayout.resolve(width: 520)
        #expect(!wide.compactDriver && !wide.compactRecording && wide.showAllowTypingInBar)

        let compact = GUISandboxToolbarLayout.resolve(width: 400)
        #expect(compact.compactDriver && !compact.compactRecording && !compact.showAllowTypingInBar)

        let narrow = GUISandboxToolbarLayout.resolve(width: 360)
        #expect(narrow.compactDriver && narrow.compactRecording && !narrow.showAllowTypingInBar)
    }

    @Test func toolbarFitsNarrow360ptInspectorWithoutOverflow() {
        let session = GUISandboxSession(id: "narrow-toolbar", directory: "/tmp")
        session.admit(999_999, name: "VeryLongDevelopmentApplicationTitle")
        session.inputLimited = true
        session.agentActed()
        #expect(session.agentActive)

        final class Recorder {
            var size: CGSize = .zero
        }

        for paused in [false, true] {
            session.paused = paused
            let recorder = Recorder()
            let view = GUISandboxToolbar(session: session, icon: nil, refit: {})
                .onGeometryChange(for: CGSize.self) { $0.size } action: { recorder.size = $0 }
                .frame(width: 360)
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: 360, height: 60),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = controller.view
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            #expect(recorder.size.width <= 360.5)
            #expect(recorder.size.height > 0 && recorder.size.height <= PanelControls.rowHeight + 0.5)
        }
    }
}
