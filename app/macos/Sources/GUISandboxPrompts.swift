import Foundation

/// The sandbox's questions, shown as approval prompts in the session's composer.
extension GUISandboxSession {
    func askInComposer(_ composer: ComposerSession) {
        requestActivation = { [weak self, weak composer] decide in
            self?.ask(
                in: composer, "Let the agent use the GUI Sandbox?",
                "It can launch apps on Pcode's hidden virtual display and click, type, take screenshots and record video in the apps it launches. It can't see or touch anything else.",
                allow: "Allow for This Session", deny: "Don't Allow", decide: decide)
        }
        requestPermission = { [weak self, weak composer] permission, decide in
            self?.ask(
                in: composer, "Pcode needs the \(permission.name) permission",
                "macOS requires it to run the agent's apps on the GUI Sandbox. In System Settings › Privacy & Security › \(permission.paneTitle): \(permission.steps)",
                detail: permission.appliesWithoutRelaunch
                    ? "The agent continues once it's granted."
                    : "macOS may ask you to reopen Pcode afterwards.",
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
