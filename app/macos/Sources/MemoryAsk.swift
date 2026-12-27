import Foundation

extension MemoryEntry {
    /// The memory as "Ask About This" quotes it. `sourceMissing` tells an agent other than the
    /// one that filed it not to look for what it can't have.
    func quote(replacing old: MemoryEntry?, scopeLabel: String, sourceMissing: Bool = false) -> ComposerQuote? {
        let state = switch status {
        case .pending: "waiting for my approval"
        case .active: "saved"
        case .declined: "declined"
        }
        let what = switch action {
        case .add: "Memory"
        case .update: "Change to a memory"
        case .remove: "Request to forget a memory"
        }
        // The lesson leads, so the row above the input shows it rather than these particulars.
        var parts: [String] = []
        if action == .update, let old { parts.append("Before: " + Self.text(old.title, old.body)) }
        let reason = action == .remove && !body.isEmpty ? "Why: \(body)" : body
        parts.append((action == .update ? "After: " : "") + Self.text(title, reason))
        parts.append("\(what), \(state), for \(scopeLabel), id \(id)."
            + (sourceMissing ? " The session that filed it can't be opened." : ""))
        return ComposerQuote(text: parts.joined(separator: "\n\n"), origin: .memory)
    }

    private static func text(_ title: String, _ body: String) -> String {
        body.isEmpty ? title : "\(title)\n\n\(body)"
    }

    /// Where to ask when the session that filed it is gone: its project, else the one the
    /// memory applies to.
    func projectFolder(exists: (String) -> Bool = { path in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }) -> String? {
        var folders = [sourceProject]
        if case .project(let path) = scope { folders.append(path) }
        return folders.first { $0.hasPrefix("/") && exists($0) }
    }
}

extension ComposerSession {
    /// A new side thread with `quote` above its input, leaving any half-typed question there.
    func askBtw(about quote: ComposerQuote) {
        startNewBtwThread()
        btwInput.quotes = [quote]
    }
}

extension Workspace {
    /// "Ask About This" on a memory: a side thread on the session that filed it, which knows
    /// why, or a new session in its project when that one is gone. Nothing is sent.
    @MainActor
    @discardableResult
    func askAbout(_ entry: MemoryEntry) -> SessionPane? {
        let old = MemoryCenter.shared.target(of: entry)
        let label = entry.scope.label { ProfileStore.shared.profile(id: $0)?.name }
        if let pane = openSessionFromNotification(sessionID: entry.sourceSession, allowWorkspaceFallback: false) {
            guard let quote = entry.quote(replacing: old, scopeLabel: label) else { return pane }
            // Conductor has no side chat.
            if pane.composer.isConductor {
                pane.composer.addQuote(quote)
            } else {
                pane.composer.askBtw(about: quote)
            }
            return pane
        }
        let folder = entry.projectFolder()
        let target = folder.map { revealProject($0) } ?? self
        guard let pane = target.newSession(directory: folder, reuseDraft: false),
              let quote = entry.quote(replacing: old, scopeLabel: label, sourceMissing: true) else { return nil }
        pane.composer.addQuote(quote)
        return pane
    }
}
