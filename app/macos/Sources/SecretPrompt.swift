import AppKit

/// The secret prompt on screen for a pane, whoever asked for it.
struct OpenSecretPrompt {
    let alert: NSAlert
    /// Names a `share_secret` prompt, so the host can dismiss that one and no other.
    var token = ""
    /// A sheet waiting behind another has no `sheetParent` yet, so keep where it belongs.
    weak var window: NSWindow?

    func cancel() {
        (alert.window.sheetParent ?? window)?
            .endSheet(alert.window, returnCode: .alertSecondButtonReturn)
    }
}

/// Asks for a secret the agent may use by name but never sees (`pcode.secret_sharing`,
/// which describes the request and the reply).
///
/// The value stays in this object until the reply: it is never drawn, logged or put in
/// the composer. A masked field holds one line, so a value with several (a private key)
/// comes in through the Paste button, which shows only its size.
@MainActor
final class SecretPrompt: NSObject, NSTextFieldDelegate {
    static let shared = "shared", saved = "saved", declined = "declined", unavailable = "unavailable"

    let alert = NSAlert()
    let token: String
    let field = NSSecureTextField(frame: .zero)
    let saveBox = NSButton(checkboxWithTitle: "Save to this profile", target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    private let hasSaved: Bool
    /// A pasted value with more than one line; typing in the field replaces it.
    private(set) var pasted: String?

    init(request: [String: Any], pane: String) {
        token = request["token"] as? String ?? ""
        hasSaved = request["has_saved"] as? Bool ?? false
        super.init()
        let name = HostRequests.visible(request["name"] as? String ?? "secret", multiline: false)
        let reason = HostRequests.visible(request["reason"] as? String ?? "", multiline: false)
        let uses = HostRequests.visible(request["uses"] as? String ?? "", multiline: false)
        alert.messageText = "Share \(name) with the agent?"
        alert.informativeText = [
            "For \(pane).",
            reason,
            uses.isEmpty ? "" : "It can be used for \(uses).",
            "The model never sees the value, only its name.",
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")

        field.placeholderString = "Value"
        field.delegate = self
        field.setAccessibilityLabel("Secret value")
        let paste = NSButton(title: "Paste", target: self, action: #selector(pasteValue))
        paste.setAccessibilityHelp("Pastes the clipboard, including values with several lines")
        let row = NSStackView(views: [field, paste])
        row.orientation = .horizontal
        status.font = .preferredFont(forTextStyle: .caption1)
        status.textColor = .secondaryLabelColor
        saveBox.isHidden = !(request["can_save"] as? Bool ?? false)
        saveBox.toolTip = "Kept in a file only you can read, for the next session that asks."
        let stack = NSStackView(views: [row, status, saveBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: saveBox.isHidden ? 48 : 74)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true
        row.widthAnchor.constraint(equalToConstant: 340).isActive = true
        alert.accessoryView = stack

        alert.addButton(withTitle: "Share")
        alert.addButton(withTitle: "Cancel")
        if hasSaved { alert.addButton(withTitle: "Use Saved Value") }
        alert.window.initialFirstResponder = field
        valueChanged()
    }

    var value: String { pasted ?? field.stringValue }

    /// Takes the clipboard whole; a one-line value goes into the field like any paste.
    func take(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.contains(where: \.isNewline) {
            pasted = trimmed
            field.stringValue = ""
        } else {
            pasted = nil
            field.stringValue = trimmed
        }
        valueChanged()
    }

    @objc private func pasteValue() {
        if let text = NSPasteboard.general.string(forType: .string) { take(text) }
    }

    func controlTextDidChange(_ notification: Notification) {
        pasted = nil
        valueChanged()
    }

    private func valueChanged() {
        alert.buttons.first?.isEnabled = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Always holds a line's height, so the sheet doesn't jump.
        status.stringValue = pasted.map {
            "Pasted \($0.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count) lines."
        } ?? " "
    }

    func reply(for response: NSApplication.ModalResponse) -> [String: Any] {
        switch response {
        case .alertFirstButtonReturn:
            return ["status": Self.shared, "value": value,
                    "save": !saveBox.isHidden && saveBox.state == .on]
        case .alertThirdButtonReturn where hasSaved:
            return ["status": Self.saved]
        default:
            return ["status": Self.declined]
        }
    }
}

extension HostRequests {
    static func shareSecret(
        _ request: [String: Any], session: ComposerSession, completion: @escaping ([String: Any]) -> Void
    ) {
        guard session.secretPrompt == nil, let window = promptWindow(for: session) else {
            completion(["status": SecretPrompt.unavailable])
            return
        }
        // Host requests arrive on the main queue (`HostRPCClient`).
        let pane = session.paneLabel
        let prompt = MainActor.assumeIsolated { SecretPrompt(request: request, pane: pane) }
        present(prompt, on: window, session: session, completion: completion)
    }

    static func present(
        _ prompt: SecretPrompt, on window: NSWindow, session: ComposerSession,
        completion: @escaping ([String: Any]) -> Void
    ) {
        session.secretPrompt = OpenSecretPrompt(alert: prompt.alert, token: prompt.token, window: window)
        // The closure keeps the prompt alive for as long as the sheet is up.
        prompt.alert.beginSheetModal(for: window) { [weak session] response in
            session?.secretPrompt = nil
            completion(prompt.reply(for: response))
        }
    }

    /// The turn that asked is gone. A late dismissal must not close a newer prompt.
    static func dismissSecret(token: String, session: ComposerSession) {
        guard !token.isEmpty, let prompt = session.secretPrompt, prompt.token == token else { return }
        prompt.cancel()
    }
}
