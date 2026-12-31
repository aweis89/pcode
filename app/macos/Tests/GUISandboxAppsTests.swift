import AppKit
import Testing
@testable import Pcode

private final class NoDisplay: VirtualDisplayBackend {
    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), VirtualDisplayError> {
        .success((901, NSObject()))
    }
    func place(_ id: CGDirectDisplayID, at origin: CGPoint) {}
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] { [CGRect(x: 0, y: 0, width: 1512, height: 982)] }
    func bounds(of id: CGDirectDisplayID) -> CGRect { CGRect(origin: CGPoint(x: 1512, y: 982), size: VirtualDisplay.size) }
    func existingDisplay() -> CGDirectDisplayID? { nil }
    func isOnline(_ id: CGDirectDisplayID) -> Bool { true }
    func requestFromProvider() -> Bool { false }
    func withCreationLock<T>(_ body: () -> T) -> T { body() }
}

/// Which apps a session may use, and what becomes of one that was already open.
@MainActor
struct GUISandboxAppsTests {
    private let defaults = UserDefaults(suiteName: "pcode.gui-sandbox.tests.\(UUID().uuidString)")!
    private static let textEdit = "com.apple.TextEdit"
    private static let calculator = "com.apple.calculator"

    private func makeSandbox(_ access: GUISandbox.Access = .ask) -> GUISandbox {
        let sandbox = GUISandbox(display: VirtualDisplay(backend: NoDisplay()), defaults: defaults)
        sandbox.isLocked = { false }
        sandbox.isGranted = { _ in true }
        sandbox.windowPoll = .milliseconds(1)
        sandbox.access = access
        sandbox.runningCopies = { _ in [] }
        sandbox.makeReady = { _, _ in }
        // Past the permission, nothing starts.
        sandbox.start = { _, _, _ in throw GUIRefusal(.launchFailed, "test") }
        return sandbox
    }

    private func launch(_ sandbox: GUISandbox, _ session: GUISandboxSession, _ target: String = textEdit) async -> [String: Any] {
        await sandbox.perform("launch", params: ["target": target], session: session)
    }

    private func code(_ reply: [String: Any]) -> String? { reply["code"] as? String }

    private func sleeper(_ command: String = "sleep 60") throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec \(command)"]
        try process.run()
        return process
    }

    // MARK: Permission

    @Test func aRuleComesBeforeTheSettingAndTheAnswer() {
        typealias S = GUISandbox
        #expect(S.decide(access: .off, rule: .allow, answer: true) == .denied)
        #expect(S.decide(access: .allow, rule: .deny, answer: true) == .denied)
        #expect(S.decide(access: .ask, rule: .allow, answer: false) == .allowed)
        #expect(S.decide(access: .allow, rule: nil, answer: false) == .allowed)
        #expect(S.decide(access: .allow, rule: .ask, answer: nil) == .ask)
        #expect(S.decide(access: .ask, rule: nil, answer: nil) == .ask)
        #expect(S.decide(access: .ask, rule: nil, answer: true) == .allowed)
        #expect(S.decide(access: .ask, rule: .ask, answer: false) == .declined)
    }

    @Test func eachAppIsAskedForOnceASession() async {
        let sandbox = makeSandbox(), session = sandbox.session("s", directory: "/tmp")
        var asked: [String?] = []
        session.requestApp = { app, decide in
            asked.append(app.bundleID)
            decide(app.bundleID == Self.textEdit ? .session : .no)
        }
        for _ in 0..<2 {
            #expect(await code(launch(sandbox, session)) == "launch_failed")
            #expect(await code(launch(sandbox, session, Self.calculator)) == "declined")
        }
        #expect(asked == [Self.textEdit, Self.calculator])
        #expect(sandbox.appRules.isEmpty)
    }

    @Test func alwaysAllowIsKeptForEverySession() async {
        let sandbox = makeSandbox(), session = sandbox.session("s", directory: "/tmp")
        session.requestApp = { _, decide in decide(.always) }
        #expect(await code(launch(sandbox, session)) == "launch_failed")
        let next = makeSandbox(), other = next.session("other", directory: "/tmp")
        other.requestApp = { _, _ in Issue.record("asked again") }
        #expect(await code(launch(next, other)) == "launch_failed")
        #expect(next.appRules.map(\.name) == ["TextEdit"])
        next.setRule(.deny, bundleID: "com.apple.textedit", name: "TextEdit")
        #expect(next.appRules.count == 1)
        #expect(await code(launch(next, other)) == "denied")
    }

    @Test func onlyAllowedAppsAreSaidToMissThePermission() {
        let sandbox = makeSandbox()
        sandbox.setRule(.allow, bundleID: Self.textEdit, name: "TextEdit")
        sandbox.setRule(.ask, bundleID: Self.calculator, name: "Calculator")
        sandbox.setRule(.deny, bundleID: "com.apple.Notes", name: "Notes")
        #expect(sandbox.appsMissingPermission().isEmpty)
        sandbox.isGranted = { _ in false }
        #expect(sandbox.appsMissingPermission() == [
            "com.apple.textedit": GUISandbox.control(Self.textEdit, name: "TextEdit"),
        ])
        sandbox.access = .off
        #expect(sandbox.appsMissingPermission().isEmpty)
    }

    /// Asking for one app must not talk the user into allowing every app.
    @Test func anAppsRowExplainsHowToAllowJustThatApp() {
        let app = GUISandboxPermission.app(bundleID: Self.textEdit, name: "TextEdit")
        #expect(app.shortSteps(limited: false).contains("Choose Apps, add TextEdit"))
        #expect(app.shortSteps(limited: true).contains("add TextEdit with +"))
        #expect(GUISandboxPermission.accessibility.shortSteps(limited: false).contains("Accessibility below"))
    }

    @Test func aPlainExecutableCanOnlyBeAllowedForTheSession() throws {
        let target = try GUILauncher.resolve("/bin/sleep", directory: "/tmp", allowSimulator: false).get()
        let app = GUISandboxApp(target)
        #expect(app.bundleID == nil && app.key == "/bin/sleep")
    }

    @Test func aLinkToAnAppsProgramIsThatApp() throws {
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: URL(fileURLWithPath: "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit"))
        defer { try? FileManager.default.removeItem(at: link) }
        let target = try GUILauncher.resolve(link.path, directory: "/tmp", allowSimulator: false).get()
        #expect(GUISandboxApp(target).bundleID == Self.textEdit)
    }

    @Test func actionsShareOnePromptAndADismissalIsNotADecline() async {
        let sandbox = makeSandbox(), session = sandbox.session("s", directory: "/tmp")
        var pending: [(GUISandboxAnswer?) -> Void] = []
        session.requestApp = { _, decide in pending.append(decide) }
        async let first = launch(sandbox, session)
        async let second = launch(sandbox, session)
        for _ in 0..<50 where (session.prompt?.waiters.count ?? 0) < 2 { await Task.yield() }
        #expect(pending.count == 1)
        // The answer about one app must not let another in.
        #expect(await code(launch(sandbox, session, Self.calculator)) == "unanswered")
        pending.first?(nil)
        for reply in await [first, second] { #expect(code(reply) == "unanswered") }
        session.requestApp = { _, decide in decide(.no) }
        #expect(await code(launch(sandbox, session)) == "declined")
    }

    @Test(arguments: [(GUISandbox.Access.allow, "launch_failed"), (.off, "disabled")])
    func changingTheSettingSettlesAShowingPrompt(access: GUISandbox.Access, expected: String) async {
        let sandbox = makeSandbox(), session = sandbox.session("s", directory: "/tmp")
        session.requestApp = { [weak session] _, decide in
            session?.settlePrompt = { decide($0.map { $0 ? .session : .no }) }
        }
        async let reply = launch(sandbox, session)
        for _ in 0..<50 where session.prompt == nil { await Task.yield() }
        sandbox.access = access
        #expect(await code(reply) == expected)
    }

    @Test func endingASessionReleasesWaitersOnItsPrompt() async {
        let sandbox = makeSandbox(), session = sandbox.session("s", directory: "/tmp")
        session.requestApp = { _, _ in }  // Never answered.
        async let reply = launch(sandbox, session)
        for _ in 0..<50 where session.prompt == nil { await Task.yield() }
        sandbox.endSession("s")
        #expect(await code(reply) == "disabled")
    }

    // MARK: Apps that were open

    /// A sandbox where TextEdit is `open` already, and a new copy runs `newCopy`.
    private func sandbox(open: Process, path: String? = nil, newCopy: String) -> GUISandbox {
        let sandbox = makeSandbox(.allow)
        sandbox.runningCopies = { target in
            [.init(pid: open.processIdentifier, name: "TextEdit", path: path ?? GUILauncher.realPath(target.appURL!))]
        }
        sandbox.start = { target, _, _ in
            let process = try sleeper(newCopy)
            return .init(pid: process.processIdentifier, name: target.name, process: process)
        }
        return sandbox
    }

    @Test func theOpenCopyIsUsedWhenANewOneQuitsAndIsNeverQuit() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "true"), session = sandbox.session("s", directory: "/tmp")
        var starts = 0
        let start = sandbox.start
        sandbox.start = { starts += 1; return try await start($0, $1, $2) }
        let reply = await launch(sandbox, session)
        #expect(reply["ok"] as? Bool == true && reply["already_open"] as? Bool == true)
        #expect(reply["pid"] as? Int == Int(open.processIdentifier))
        #expect(session.apps.map(\.pid) == [open.processIdentifier])
        #expect(sandbox.display.holders == [session.holderKey])

        // Someone else's now, and this build isn't tried again.
        let other = sandbox.session("other", directory: "/tmp")
        #expect(await code(launch(sandbox, other)) == "in_use")
        #expect(starts == 1)

        let closed = await sandbox.perform("close", params: [:], session: session)
        #expect((closed["message"] as? String)?.contains("stays open") == true && (closed["closed"] as? [Int])?.isEmpty == true)
        #expect(open.isRunning && session.apps.isEmpty && session.lastClosed == "TextEdit is back on your screen")
        #expect(sandbox.display.holders.isEmpty)

        // Free again; ending the session, denying the app and turning the sandbox off spare it too.
        #expect(await launch(sandbox, other)["ok"] as? Bool == true)
        sandbox.endSession("other")
        #expect(await launch(sandbox, session)["ok"] as? Bool == true)
        sandbox.access = .off
        try await Task.sleep(for: .milliseconds(100))
        #expect(open.isRunning && sandbox.sessions.isEmpty)
    }

    @Test func aNewCopyThatStaysIsUsedInstead() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "sleep 60"), session = sandbox.session("s", directory: "/tmp")
        let reply = await launch(sandbox, session)
        #expect(reply["ok"] as? Bool == true && reply["already_open"] == nil)
        let pid = try #require(session.apps.first?.pid)
        #expect(pid != open.processIdentifier && !session.isBorrowed(pid))
        sandbox.endSession("s")
        #expect(open.isRunning)
    }

    /// Otherwise the agent would test the old build and believe it was the new one.
    @Test(arguments: ["false", "sh -c 'kill -SEGV $$'"])
    func aNewCopyThatFailsIsNotMistakenForOneThatDefers(command: String) async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: command), session = sandbox.session("s", directory: "/tmp")
        #expect(await code(launch(sandbox, session)) == "launch_failed")
        #expect(session.apps.isEmpty && open.isRunning)
    }

    @Test func aCopyFromElsewhereIsNamedButNotUsed() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, path: "/Applications/Other.app", newCopy: "true")
        let session = sandbox.session("s", directory: "/tmp")
        let reply = await launch(sandbox, session)
        #expect(code(reply) == "launch_failed" && (reply["error"] as? String)?.contains("/Applications/Other.app") == true)
        #expect(session.apps.isEmpty)
    }

    @Test func macOSAnsweringWithTheOpenCopyDoesNotMakeItOurs() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "true"), session = sandbox.session("s", directory: "/tmp")
        sandbox.start = { target, _, _ in .init(pid: open.processIdentifier, name: target.name, process: nil) }
        #expect(await launch(sandbox, session)["already_open"] as? Bool == true)
        #expect(session.isBorrowed(open.processIdentifier))
        sandbox.endSession("s")
        #expect(open.isRunning)
    }

    @Test func aRunningCopyFromElsewhereIsNeverTakenForANewOne() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, path: "/Applications/Other.app", newCopy: "true")
        let session = sandbox.session("s", directory: "/tmp")
        sandbox.start = { target, _, _ in .init(pid: open.processIdentifier, name: target.name, process: nil) }
        #expect(await code(launch(sandbox, session)) == "launch_failed")
        sandbox.endSession("s")
        #expect(open.isRunning && session.apps.isEmpty)
    }

    @Test func closingALaunchDoesNotBringInTheOpenCopy() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "sleep 60"), session = sandbox.session("s", directory: "/tmp")
        sandbox.runSweep = { _ in .init() }  // No window yet, so the launch waits.
        async let reply = launch(sandbox, session)
        for _ in 0..<500 where session.apps.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        _ = await sandbox.perform("close", params: [:], session: session)
        #expect(await code(reply) == "disabled")
        #expect(session.apps.isEmpty && open.isRunning)
    }

    @Test func theAgentCannotQuitTheUsersAppByShortcut() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "true"), session = sandbox.session("s", directory: "/tmp")
        #expect(await launch(sandbox, session)["ok"] as? Bool == true)
        let reply = await sandbox.perform("press", params: ["key": "q", "modifiers": ["cmd"]], session: session)
        #expect(code(reply) == "not_allowed" && (reply["error"] as? String)?.contains("gui_close") == true)
        sandbox.endSession("s")
    }

    @Test func pausingWhileTheOpenCopyIsFetchedGivesItBack() async throws {
        let open = try sleeper()
        defer { open.terminate() }
        let sandbox = sandbox(open: open, newCopy: "true"), session = sandbox.session("s", directory: "/tmp")
        sandbox.makeReady = { [weak session] _, _ in session?.paused = true }
        #expect(await code(launch(sandbox, session)) == "disabled")
        #expect(session.apps.isEmpty && open.isRunning && sandbox.display.holders.isEmpty)
    }
}
