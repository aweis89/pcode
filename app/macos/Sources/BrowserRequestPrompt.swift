import Foundation

/// The agent's request for a browser (`browser_request`), shown as an approval prompt in the
/// session's composer: Pcode's own, the user's, or none.
extension ComposerSession {
    /// Always completes, once. `id` names the question for `endBrowserRequest`.
    func askForBrowser(id: String, reason: String, completion: @escaping ([String: Any]) -> Void) {
        // Never replace another prompt (a tool confirm).
        guard pendingApproval == nil else {
            return completion(["ok": false, "error": "Another question is waiting for the user."])
        }
        let reason = HostRequests.visible(reason, multiline: false)
        let approval = PendingApproval(
            title: "Let the agent use a browser?",
            message: "Pcode's Browser opens beside this session, signed in only to sites you saved for this project. "
                + "In your own Chrome or Edge, the agent can act as every account you're signed in to.",
            detail: reason.isEmpty ? "" : "What for: \(reason)",
            allowLabel: "Use Pcode's Browser", denyLabel: "Don't Allow", alternativeLabel: "Use My Browser"
        ) { [weak self] choice in
            self?.browserRequest = nil
            switch choice {
            case .accept, .always: completion(["ok": true, "choice": "live"])
            case .alternative: completion(["ok": true, "choice": "own"])
            case .decline: completion(["ok": true, "choice": "none"])
            case .cancel: completion(["ok": false, "error": "The question was dismissed without an answer."])
            }
        }
        browserRequest = (id, approval.id)
        pendingApproval = approval
    }

    /// The agent stopped waiting: take its question down, unless a newer one has its place.
    /// False when it isn't here: with two apps on one session, the other has it.
    func endBrowserRequest(id: String) -> Bool {
        guard let browserRequest, browserRequest.id == id else { return false }
        resolveApproval(.cancel, id: browserRequest.approval)
        return true
    }
}
