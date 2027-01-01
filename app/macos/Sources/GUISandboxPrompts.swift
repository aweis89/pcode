import Foundation

/// The sandbox's questions, shown as approval prompts in the session's composer.
extension GUISandboxSession {
    func askInComposer(_ composer: ComposerSession) {
        isTurnRunning = { [weak composer] in composer?.isTurnRunning ?? false }
        onUserControl = { [weak composer] in composer?.reportGUIControl($0.rawValue) }
        requestApp = { [weak self, weak composer] app, decide in
            self?.ask(
                in: composer, "Let the agent use \(app.name)?",
                "It can see, click, type and record video in the app, signed in as you are there. That happens on Pcode's hidden display. If \(app.name) is open and allows only one copy, its windows move there until the agent is done.",
                detail: app.bundleID ?? app.path,
                allow: "Allow for This Session", always: app.bundleID == nil ? nil : "Always Allow", deny: "Don't Allow"
            ) { choice in
                switch choice {
                case .accept, .alternative: decide(.session)
                case .always: decide(.always)
                case .decline: decide(.no)
                case .cancel: decide(nil)  // Dismissed or replaced, not refused.
                }
            }
        }
        requestPermission = { [weak self, weak composer] permission, decide in
            self?.ask(
                in: composer, permission.question,
                "\(permission.reason) In System Settings › Privacy & Security › \(permission.paneTitle): \(permission.steps)",
                detail: permission.appliesWithoutRelaunch ? "The agent continues once it's granted." : "",
                allow: "Open System Settings", deny: "Not Now"
            ) { choice in
                switch choice {
                case .accept, .always, .alternative: decide(true)
                case .decline: decide(false)
                case .cancel: decide(nil)
                }
            }
        }
    }

    private func ask(
        in composer: ComposerSession?, _ title: String, _ message: String, detail: String = "",
        allow: String, always: String? = nil, deny: String, decide: @escaping (PendingApproval.Choice) -> Void
    ) {
        // Never replace another prompt (a tool confirm): no answer, ask again later.
        guard let composer, composer.pendingApproval == nil else { return decide(.cancel) }
        let approval = PendingApproval(
            title: title, message: message, detail: detail, allowLabel: allow, denyLabel: deny,
            alwaysLabel: always, settingsEntry: "agents.guiSandbox.access", resolve: decide)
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
