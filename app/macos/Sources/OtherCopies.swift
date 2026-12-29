import AppKit

/// Each install goes to its own path, so opening Pcode after an update starts a second copy
/// beside the one still running, and both attach to the same sessions. Offer to replace it.
@MainActor
enum OtherCopies {
    /// How long a copy may take to save its state and quit.
    private static let patience: TimeInterval = 15

    /// The question and the wait run the event loop, in which a shortcut, a menu or becoming
    /// active again must not open the workspace early. Main thread only.
    nonisolated(unsafe) private(set) static var isAsking = false

    /// Ask about other running copies of this app and quit them if told to. Called before the
    /// workspace opens and returns once they are gone, so it restores what they saved. A launch
    /// by an agent doesn't ask: the question would come up over whatever the user is doing.
    static func offerToReplace() {
        guard !AlertSound.isUnattended, let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
        guard !others.isEmpty else { return }

        isAsking = true
        defer { isAsking = false }
        // A copy started from a shell isn't in front yet.
        NSApp.activate(ignoringOtherApps: true)
        let question = question(count: others.count)
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.details
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: question.keep).keyEquivalent = "\u{1b}"
        guard alert.runModalOnUserScreen() == .alertFirstButtonReturn else { return }

        for other in others { other.terminate() }
        let gone = waitUntil(patience) { others.allSatisfy { hasExited($0.processIdentifier) } }
        GlobalHotkeys.shared.retry()
        guard !gone else { return }
        let stuck = NSAlert()
        stuck.messageText = "The other Pcode didn't quit"
        stuck.informativeText = "It may be waiting for an answer in one of its windows. Quit it there; this one opens now."
        stuck.runModalOnUserScreen()
    }

    nonisolated static func question(count: Int) -> (title: String, details: String, keep: String) {
        let one = count == 1
        return (
            one ? "Replace the Pcode that's already open?" : "Replace the \(count) copies of Pcode already open?",
            "Sessions keep running, turns included, and reopen here. "
                + "Shells and sandboxed apps in the other \(one ? "copy" : "copies") close, and unsaved file edits there are lost.",
            one ? "Keep Both" : "Keep All")
    }

    nonisolated static func hasExited(_ pid: pid_t) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Whether `done` came true within `limit`. Timers and main-queue work go on meanwhile, clicks wait.
    static func waitUntil(_ limit: TimeInterval, _ done: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: limit)
        while !done() {
            guard Date() < deadline else { return false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }
}

extension NSAlert {
    /// Origin for a modal alert of `size` inside `visibleFrame`: horizontally centered and
    /// slightly above vertical center (AppKit's alert placement), clamped inside `visibleFrame`.
    nonisolated static func centeredOrigin(for size: CGSize, in visibleFrame: CGRect) -> CGPoint {
        let rawX = visibleFrame.minX + (visibleFrame.width - size.width) / 2
        let rawY = visibleFrame.minY + (visibleFrame.height - size.height) * (2.0 / 3.0)
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - size.height)
        return CGPoint(
            x: min(max(rawX, visibleFrame.minX), maxX).rounded(),
            y: min(max(rawY, visibleFrame.minY), maxY).rounded()
        )
    }

    /// Run this alert modally on a physical display so an unparented alert never lands invisibly
    /// on Pcode's off-screen GUI Sandbox virtual display. Must be called on the main thread,
    /// matching `NSAlert.runModal()`.
    @discardableResult
    func runModalOnUserScreen() -> NSApplication.ModalResponse {
        MainActor.assumeIsolated {
            guard !AlertSound.isUnattended else { return runModal() }
            return runModalKeepingOffVirtualDisplay(
                needsRescue: { window in
                    guard let screen = window.screen else { return true }
                    return screen.isPcodeVirtualDisplay
                },
                targetVisibleFrame: {
                    guard let screen = NSScreen.userScreen(),
                          !screen.isPcodeVirtualDisplay else { return nil }
                    return screen.visibleFrame
                }
            )
        }
    }

    @MainActor
    @discardableResult
    func runModalKeepingOffVirtualDisplay(
        needsRescue: @escaping (NSWindow) -> Bool,
        targetVisibleFrame: @escaping () -> CGRect?
    ) -> NSApplication.ModalResponse {
        layout()
        let panel = window
        var modalActive = true
        var rescuing = false
        defer { modalActive = false }

        func rescueIfNeeded() {
            guard modalActive, !rescuing, NSApp.modalWindow === panel, panel.isVisible,
                  needsRescue(panel), let frame = targetVisibleFrame() else { return }
            let origin = Self.centeredOrigin(for: panel.frame.size, in: frame)
            guard panel.frame.origin != origin else { return }
            rescuing = true
            defer { rescuing = false }
            panel.setFrameOrigin(origin)
            panel.orderFront(nil)
        }

        // Pre-position before `runModal()`, then re-check once AppKit runs its own centering
        // and orders the panel in.
        if let frame = targetVisibleFrame() {
            panel.setFrameOrigin(Self.centeredOrigin(for: panel.frame.size, in: frame))
        }
        let center = NotificationCenter.default
        let observers = [NSWindow.didBecomeKeyNotification, NSWindow.didChangeScreenNotification].map { name in
            center.addObserver(forName: name, object: panel, queue: nil) { _ in
                MainActor.assumeIsolated { rescueIfNeeded() }
            }
        }
        defer { observers.forEach { center.removeObserver($0) } }
        // `DispatchQueue.main` does not drain in `modalPanel` mode; schedule on the run loop so
        // this runs on the modal loop's first turn even when the app isn't key yet.
        RunLoop.main.perform(inModes: [.modalPanel]) {
            MainActor.assumeIsolated { rescueIfNeeded() }
        }
        return runModal()
    }
}
