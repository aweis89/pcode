import Foundation

/// The sandbox's questions, shown as approval prompts in the session's composer.
extension GUISandboxSession {
    func askInComposer(_ composer: ComposerSession) {
        isTurnRunning = { [weak composer] in composer?.isTurnRunning ?? false }
        onUserControl = { [weak composer] in composer?.reportGUIControl($0.rawValue) }
        requestActivation = { [weak self, weak composer] decide in
            self?.ask(
                in: composer, "Let the agent use the GUI Sandbox?",
                "It can launch apps on Pcode's hidden virtual display and click, type, take screenshots and record video in the apps it launches. It can't see or touch anything else.",
                allow: "Allow for This Session", deny: "Don't Allow", decide: decide)
        }
        requestPermission = { [weak self, weak composer] permission, decide in
            self?.ask(
                in: composer, permission.question,
                "\(permission.reason) In System Settings › Privacy & Security › \(permission.paneTitle): \(permission.steps)",
                detail: permission.appliesWithoutRelaunch ? "The agent continues once it's granted." : "",
                allow: "Open System Settings", deny: "Not Now", decide: decide)
        }
    }

    private func ask(
        in composer: ComposerSession?, _ title: String, _ message: String, detail: String = "",
        allow: String, deny: String, decide: @escaping (Bool?) -> Void
    ) {
        // Never replace another prompt (a tool confirm): no answer, ask again later.
        guard let composer, composer.pendingApproval == nil else { return decide(nil) }
        let approval = PendingApproval(
            title: title, message: message, detail: detail, allowLabel: allow, denyLabel: deny,
            settingsEntry: "agents.guiSandbox.access"
        ) { choice in
            switch choice {
            case .accept: decide(true)
            case .decline: decide(false)
            case .cancel: decide(nil)  // Dismissed or replaced, not refused.
            }
        }
        composer.pendingApproval = approval
        settlePrompt = { [weak composer] answer in
            composer?.resolveApproval(answer.map { $0 ? .accept : .decline } ?? .cancel, id: approval.id)
        }
    }
}

extension GUISandboxPermission {
    fileprivate var question: String {
        if case .app(_, let app) = self { return "Let Pcode control \(app)?" }
        return "Pcode needs the \(name) permission"
    }

    fileprivate var reason: String {
        switch self {
        case .app: "macOS requires it to run the app on the GUI Sandbox."
        case .accessibility: "macOS requires it to send keys, scroll and click anywhere in the agent's apps."
        case .screenRecording: "macOS requires it to show the agent's apps and take screenshots of them."
        }
    }
}
