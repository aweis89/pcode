import AppKit
import Foundation

/// Everything the session host asks of the native composer, in one place.
///
/// The host hands a terminal-side command back with `run_command` (anything in
/// `TERMINAL_COMMANDS`, `pcode.controller`), and asks its latest client for popups:
/// `choose_model`, `read_secret`, `share_secret`, `browse_jobs`, `read_asides`. Every request gets a
/// reply, or the host's command would wait on it forever.
///
/// Terminal commands and popups go to the native router (`NativeCommands`); what
/// it has no native answer for is said plainly in a toast.
///
/// Which commands are the session's and which the composer's is the command catalog's
/// call (`CommandCatalog.handling(for:)`); this runs the composer's.
enum HostRequests {
    /// Controls and directional overrides as escapes, not invisible formatting, so what an
    /// approval card shows is what will run.
    static func visible(_ text: String, multiline: Bool) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if multiline && scalar == "\n" {
                result.append("\n")
            } else if scalar.properties.isBidiControl || scalar.properties.generalCategory == .control
                        || CharacterSet.newlines.contains(scalar) {
                result += "\\u{\(String(scalar.value, radix: 16))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func mcpConfirm(args: [Any], session: ComposerSession, reply: @escaping (String) -> Void) {
        session.resolveApproval(.cancel)
        guard let values = args as? [String], values.count == 3,
              values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            reply("cancel")
            return
        }
        session.pendingApproval = PendingApproval(
            mcpServer: visible(values[0], multiline: false), mcpToken: values[2],
            title: "MCP request",
            message: visible(values[1], multiline: true), detail: "",
            allowLabel: "Accept", denyLabel: "Decline"
        ) { reply($0.rawValue) }
    }

    static func handle(
        id: Int, method: String, args: [Any], kwargs: [String: Any],
        session: ComposerSession, client: HostRPCClient
    ) {
        switch method {
        case "run_command":
            let text = (args.first as? String) ?? (kwargs["text"] as? String) ?? ""
            runTerminalCommand(text, session: session, client: client)
            client.reply(id: id, result: nil)
        case "choose_model":
            let values = (args.first as? [String]) ?? []
            let providers = (args.count > 1 ? args[1] as? [String] : nil) ?? []
            let current = args.count > 2 ? args[2] as? String : nil
            let allowTeams = !session.isConductor
                && (providers.contains("team") || values.contains { $0.hasPrefix("team:") })
            var pickerProviders = providers
            if !pickerProviders.contains("chain") { pickerProviders.append("chain") }
            if allowTeams, !pickerProviders.contains("team") { pickerProviders.append("team") }
            var teams = allowTeams ? session.cachedTeams() : []
            if allowTeams, let activeTeam = session.state.team,
               !teams.contains(where: { $0.name == activeTeam.name }) {
                teams.append(activeTeam)
            }
            // Replaced by the new one, so the composer mustn't take the keyboard back.
            session.cancelWithoutRefocus(session.modelPicker)
            session.modelPicker = NativeCommands.chooseModel(
                values: values, providers: pickerProviders, current: current,
                teams: teams,
                auto: session.cachedAutoChoice,
                context: .live(session: session, client: client)
            ) { [weak session] choice in
                session?.modelPicker = nil
                // Nil is "cancelled", as when a terminal's picker is closed.
                client.reply(id: id, result: choice)
            }
        case "read_secret":
            let title = (args.first as? String) ?? "pcode"
            let prompt = (args.count > 1 ? args[1] as? String : nil) ?? ""
            let detail = (args.count > 2 ? args[2] as? String : nil) ?? ""
            readSecret(title: title, prompt: prompt, detail: detail, session: session) { secret in
                client.reply(id: id, result: secret)
            }
        case "share_secret":
            shareSecret(args.first as? [String: Any] ?? [:], session: session) {
                client.reply(id: id, result: $0)
            }
        case "dismiss_secret":
            dismissSecret(token: args.first as? String ?? "", session: session)
            client.reply(id: id, result: nil)
        case "mcp_confirm":
            mcpConfirm(args: args, session: session) { client.reply(id: id, result: $0) }
        case "mcp_dismiss":
            // A late cancellation must not close a newer or non-MCP approval.
            if args.count == 1, let token = args.first as? String, session.pendingApproval?.mcpToken == token {
                session.resolveApproval(.cancel)
            }
            client.reply(id: id, result: nil)
        case "confirm":
            let title = (args.first as? String) ?? "Confirm action?"
            let message = (args.count > 1 ? args[1] as? String : nil) ?? ""
            let detail = (args.count > 2 ? args[2] as? String : nil) ?? ""
            let allowLabel = (args.count > 3 ? args[3] as? String : nil) ?? "Allow"
            let denyLabel = (args.count > 4 ? args[4] as? String : nil) ?? "Deny"
            let code = (args.count > 5 ? args[5] as? String : nil) ?? ""
            session.resolveApproval(.cancel)
            session.pendingApproval = PendingApproval(
                title: visible(title, multiline: false),
                message: visible(message, multiline: true),
                detail: visible(detail, multiline: true),
                allowLabel: allowLabel,
                denyLabel: denyLabel,
                code: visible(code, multiline: true)
            ) { choice in
                client.reply(id: id, result: choice == .accept)
            }
        case "browse_jobs":
            // Replied at once: the host's command queue must not wait on the sheet.
            NativeCommands.browseJobs(context: .live(session: session, client: client))
            client.reply(id: id, result: nil)
        case "read_asides":
            let thread = (args.count > 1 ? args[1] as? String : nil).flatMap { $0.isEmpty ? nil : $0 }
            NativeCommands.readAsides(context: .live(session: session, client: client), thread: thread)
            client.reply(id: id, result: nil)
        case "browser_action":
            let action = (args.first as? String) ?? (kwargs["action"] as? String) ?? ""
            let params = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? (kwargs["params"] as? [String: Any]) ?? [:]
            guard let handler = session.onBrowserAction else {
                client.reply(id: id, result: ["ok": false, "error": "No side-pane browser is attached to this session."])
                return
            }
            handler(action, params) { result in
                client.reply(id: id, result: result)
            }
        case "gui_action":
            let action = (args.first as? String) ?? (kwargs["action"] as? String) ?? ""
            let params = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? (kwargs["params"] as? [String: Any]) ?? [:]
            guard let handler = session.onGUIAction else {
                client.reply(id: id, result: ["ok": false, "code": "disabled", "error": "This session can't use the GUI Sandbox."])
                return
            }
            handler(action, params) { result in
                client.reply(id: id, result: result)
            }
        case "workspace_action":
            let action = (args.first as? String) ?? (kwargs["action"] as? String) ?? ""
            let params = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? (kwargs["params"] as? [String: Any]) ?? [:]
            guard let handler = session.onWorkspaceAction else {
                client.reply(id: id, result: ["ok": false, "error": "Workspace control is only available to Conductor."])
                return
            }
            handler(action, params) { result in
                client.reply(id: id, result: result)
            }
        default:
            client.replyError(id: id, type: "PermissionError", message: "\(method) is not supported by Pcode.app's composer.")
        }
    }

    /// A terminal command typed in the composer, or handed back by the host: run
    /// natively (`NativeCommands`), else say it isn't. `client` is nil before attach.
    static func runTerminalCommand(_ text: String, session: ComposerSession, client: HostRPCClient?) {
        if !NativeCommands.run(text, context: .live(session: session, client: client)) {
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) ?? text
            session.showToast("\(name) isn't in the native composer yet.")
        }
    }

    /// The window a session's prompt belongs on, if the app has one for it.
    static func promptWindow(for session: ComposerSession) -> NSWindow? {
        session.textView?.window
            ?? WorkspaceController.existing?.workspace.commandPane(for: session)?.commandWorkspace?.window
    }

    /// The host needs a secret (an API key, a sign-in code): ask for it in a sheet on the
    /// workspace window, naming the pane it is for (it may not be the one shown). Closing
    /// the pane cancels it (`ComposerSession.stop`), which answers nil.
    static func readSecret(
        title: String, prompt: String, detail: String, session: ComposerSession,
        completion: @escaping (String?) -> Void
    ) {
        guard session.secretPrompt == nil, let window = promptWindow(for: session) else {
            // One prompt at a time, and never an app-modal one with no window to own it.
            completion(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = title
        let pane = "For \(session.paneLabel)."
        alert.informativeText = [pane, prompt, detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        session.secretPrompt = OpenSecretPrompt(alert: alert, window: window)
        alert.beginSheetModal(for: window) { [weak session] response in
            session?.secretPrompt = nil
            completion(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}
