import AppKit
import Foundation

/// The `/btw` side chat for a native-composer pane: opens immediately on `/btw QUESTION`,
/// on bare `/btw` or Ctrl+Q (empty, ready for a first question, when there are no threads
/// yet), or when an answer arrives in the background.
/// Follow-ups go through the side chat's own composer (`BtwInput`) so the main composer
/// always stays dedicated to the main conversation.
extension ComposerSession {
    /// The side questions oldest first, as the host keeps them.
    var asideList: [[String: Any]] { asideOrder.compactMap { asides[$0] } }

    /// `Asides.latest`: the newest unread answer, else the newest question.
    static func latestThread(_ asides: [[String: Any]]) -> String? {
        let unread = asides.filter { ($0["status"] as? String) != "running" && ($0["read"] as? Bool) != true }
        return ((unread.last ?? asides.last)?["thread"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Thread names in the order they were started.
    static func threads(_ asides: [[String: Any]]) -> [String] {
        var seen: Set<String> = []
        return asides.compactMap { $0["thread"] as? String }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// `read_asides`: show `wanted` or the newest thread (Ctrl+\ steps to the others).
    /// With no thread at all it opens on `newBtwThread`, ready for a first question.
    func openBtw(thread wanted: String? = nil, focusInput: Bool = true) {
        guard !isConductor else { return }
        let current = asideList
        guard let host = hostID ?? existingHostID else {
            return showToast("The side chat opens once the session connects.")
        }
        if onBtwWillOpen?(focusInput) == false { return }
        let thread = wanted ?? Self.latestThread(current) ?? Self.newBtwThread
        let changed = !btwDrawer.isOpen || btwDrawer.thread?.thread != thread
        btwError = nil
        if changed { btwInput.threadChanged(to: thread) }
        btwDrawer.show(
            host: host,
            thread: thread,
            initialAsides: current.compactMap(AsideState.init(json:)),
            focusInput: focusInput
        )
        refreshBtwCompletionCatalog()
        if changed { btwCompletion.close() }
        if thread != Self.newBtwThread { markThreadRead(thread) }
    }

    /// Keep the `/btw` side chat's completion catalog synced with the current thread
    /// state (`newBtwThread` vs an active thread) and the session's model list.
    func refreshBtwCompletionCatalog() {
        let hasThread = btwDrawer.thread.map { $0.thread != Self.newBtwThread } ?? false
        btwCompletion.catalog = CommandCatalog.btw(
            hasThread: hasThread,
            models: completion.catalog.snapshot.models)
        btwInput.refreshCommandMark()
    }

    /// The side chat's "no thread yet" state: what it sends starts a new `/btw` thread.
    static let newBtwThread = ""

    /// Show the side chat ready for a new question, beside any existing threads.
    func startNewBtwThread() {
        openBtw(thread: Self.newBtwThread, focusInput: true)
    }

    /// Bare `/btw` (or `/side`): the side chat, which the app opens itself so an empty
    /// one is ready for a first question rather than the host refusing.
    static func isBareBtw(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "/btw" || trimmed == "/side"
    }

    /// Any `/btw` (or `/side`) command, bare or with arguments.
    static func isBtwCommand(_ text: String) -> Bool {
        guard let first = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return false }
        return first == "/btw" || first == "/side"
    }

    /// Whether the side chat sends `text` to a model, rather than running it as a command.
    static func isBtwQuestion(_ text: String) -> Bool {
        if isBtwCommand(text) { return !isBareBtw(text) }
        let first = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first ?? ""
        // `/etc/hosts …` is a path, so a question.
        return !text.hasPrefix("/") || first.dropFirst().contains("/")
    }

    /// The `$PROVIDER:MODEL[+EFFORT]` or `+EFFORT` word the side chat's model and
    /// effort pills add to what it sends (`pcode.aside.word_target`); nil sends as is.
    static func btwTargetWord(model: String?, effort: String?) -> String? {
        let model = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = (effort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffix = effortLevels.contains(effort) ? "+\(effort)" : ""
        let parts = SessionMetadataDisplay.splitModel(model)
        if let provider = parts.provider, provider.lowercased() != "team", !model.contains(where: \.isWhitespace) {
            return "$\(model)\(suffix)"
        }
        return suffix.isEmpty ? nil : suffix
    }

    /// `text` with `target` in front, unless it already names a target of its own
    /// (two would read as asking two models, which a follow-up refuses).
    static func btwTargeted(_ text: String, target: String?) -> String {
        guard let target else { return text }
        let namesOwn = text.split(whereSeparator: \.isWhitespace).contains { isTargetWord(String($0)) }
        return namesOwn ? text : "\(target) \(text)"
    }

    /// Whether the host reads `word` as a target (`pcode.aside.word_target`): closing
    /// punctuation dropped, a `+EFFORT`, or a `$provider:model[+EFFORT]` with a
    /// provider-shaped prefix (never `$HOME` or `$PATH:/usr/bin`).
    static func isTargetWord(_ word: String) -> Bool {
        var core = Substring(word)
        while let last = core.last, ".,;:!?)".contains(last) { core = core.dropLast() }
        if core.hasPrefix("+") { return effortLevels.contains(String(core.dropFirst())) }
        guard core.hasPrefix("$") else { return false }
        var model = core.dropFirst()
        if let plus = model.lastIndex(of: "+"), effortLevels.contains(String(model[model.index(after: plus)...])) {
            model = model[..<plus]
        }
        guard let colon = model.firstIndex(of: ":") else { return false }
        let provider = model[..<colon]
        return !provider.isEmpty && !model[model.index(after: colon)...].isEmpty
            && provider.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Switch the open side chat directly to `thread`.
    func selectBtwThread(_ thread: String) {
        openBtw(thread: thread, focusInput: true)
    }

    /// Ctrl+Q or clicking the activity strip pill: toggle the side chat open/closed.
    func toggleBtw() {
        guard !isConductor else {
            showToast("/btw is not supported in Conductor.")
            return
        }
        if btwDrawer.isOpen {
            closeBtw()
            focus()
            return
        }
        let all = Self.threads(asideList)
        let preferred = btwDrawer.lastThread.flatMap { all.contains($0) ? $0 : nil }
        openBtw(thread: preferred ?? Self.latestThread(asideList), focusInput: true)
    }

    func closeBtw() {
        btwError = nil
        btwCompletion.close()
        btwInput.cancelPendingFocus()
        if btwDrawer.thread != nil { btwDrawer.close() }
        refreshBtwCompletionCatalog()
    }

    /// Ctrl+\: the next older thread (newest first, wrapping), matching `btw_view.next_thread`.
    func nextBtwThread() -> Bool {
        guard !isConductor, btwDrawer.isOpen, let current = btwDrawer.thread?.thread else { return false }
        let newestFirst = Array(Self.threads(asideList).reversed())
        // From a new thread, even a single existing one is somewhere to go.
        guard newestFirst.count > 1 || (current == Self.newBtwThread && !newestFirst.isEmpty) else { return true }
        let next = newestFirst[((newestFirst.firstIndex(of: current) ?? -1) + 1) % newestFirst.count]
        openBtw(thread: next, focusInput: true)
        return true
    }

    /// Whether a background settled side answer should auto-open (`btw_auto_open`, default on).
    static func shouldAutoOpen(preferences: [String: Any] = Preferences.load()) -> Bool {
        (preferences["btw_auto_open"] as? String) != "off"
    }

    /// A side question changed: keep the shown thread marked read, and open the side chat
    /// for a fresh answer (when `btw_auto_open` is on) without stealing the main composer's focus.
    func asideChanged(_ aside: [String: Any], answered: Bool) {
        guard !isConductor else { return }
        guard let thread = aside["thread"] as? String else { return }
        if btwDrawer.isOpen, btwDrawer.thread?.thread == thread {
            markThreadRead(thread)
        } else if answered, !btwDrawer.isOpen, Self.shouldAutoOpen() {
            openBtw(thread: thread, focusInput: false)
        }
    }

    /// The host learns the shown answers were read, so nothing shows them as ready.
    private func markThreadRead(_ thread: String) {
        let ids = asideList.filter {
            $0["thread"] as? String == thread && ($0["status"] as? String) != "running" && ($0["read"] as? Bool) != true
        }.compactMap { $0["id"] as? String }
        guard !ids.isEmpty else { return }
        for id in ids { asides[id]?["read"] = true }
        sendIntent("asides_read", [ids])
        refreshAsideCounts()
    }

    /// Submit from the dedicated `/btw` mini-composer. Returns true when the draft
    /// should clear; on host failure `onRestore` puts the draft back. `target` is the
    /// pills' `btwTargetWord`, added to a question that names none itself; `quotes` are what a
    /// question is about. `mode` matters only while the thread's answer runs.
    func submitBtw(
        _ raw: String, about quotes: [ComposerQuote] = [], target: String? = nil, mode: SendMode = .steering,
        onRestore: @escaping (String) -> Void
    ) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, btwDrawer.isOpen, let thread = btwDrawer.thread?.thread else { return false }
        btwError = nil
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let first = parts.first.map(String.init) else { return false }
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        // The target first: a `$model` the quotes mention is not one the question names.
        func asking(_ question: String) -> String {
            ComposerQuote.prompt(Self.btwTargeted(question, target: target), about: quotes)
        }
        if Self.isBtwQuestion(text), !Self.isBtwCommand(text) {
            let question = asking(text)
            if thread == Self.newBtwThread {
                // The host opens the new thread here once it starts (`read_asides`).
                // The draft stays until then: a refusal (reported in the conversation)
                // leaves it to fix and send again.
                sendSessionCommand("/btw \(question)")
                return false
            } else {
                // Steering is the host's default, and all an older host knows.
                let args = [thread, question] + (mode == .steering ? [] : [mode.rawValue])
                askHostBtw("follow_up_aside", args, restoring: text, onRestore: onRestore)
            }
            return true
        }
        let needsThread: Set<String> = ["/merge", "/summarize", "/copy"]
        if thread == Self.newBtwThread, needsThread.contains(first) {
            btwError = "No side thread yet: ask a question first."
            return false
        }
        switch first {
        case "/close":
            closeBtw()
            focus()
            return true
        case "/stop":
            cancelBtw()
            return true
        case "/merge", "/summarize":
            let action = first == "/merge" ? "merge" : "summary"
            askHostBtw("keep_thread", [thread, action, argument], restoring: text, onRestore: onRestore) { [weak self] in
                if self?.btwDrawer.thread?.thread == thread {
                    self?.closeBtw()
                    self?.focus()
                }
            }
            return true
        case "/copy":
            copyBtwAnswer(thread)
            return true
        case "/btw", "/side":
            if argument.isEmpty {
                openBtw(focusInput: true)
            } else {
                sendSessionCommand("\(first) \(asking(argument))")
            }
            return true
        default:
            btwError = "Unknown side command: \(first)"
            return false
        }
    }

    /// Merge or summarize `thread` into the main conversation from the native UI.
    func keepBtwThread(_ thread: String, action: String, instructions: String = "") {
        btwError = nil
        askHostBtw("keep_thread", [thread, action, instructions], restoring: nil, onRestore: { _ in }) { [weak self] in
            if self?.btwDrawer.thread?.thread == thread {
                self?.closeBtw()
                self?.focus()
            }
        }
    }

    /// Stop every running side answer.
    func cancelBtw() {
        sendIntent("cancel_asides", [])
    }

    /// Copy the latest settled answer in `thread` to the pasteboard.
    func copyBtwAnswer(_ thread: String) {
        let answers = asideList.filter { $0["thread"] as? String == thread }
            .compactMap { ($0["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let latest = answers.last else {
            return showToast("No answer to copy yet.")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(latest, forType: .string)
        showToast("Copied side answer.")
    }

    /// Open a new session with a reference to `thread` in its draft, under an empty line
    /// for the request. Nothing is sent.
    func referenceBtwInNewSession(_ thread: String) {
        guard let reference = Self.btwReference(
            to: asideList.compactMap(AsideState.init(json:)).filter { $0.thread == thread })
        else { return showToast("This side thread isn't saved, so another session can't read it.") }
        guard let composer = onNewSession?() else { return }
        // Asked for first: `replaceText` does nothing before the editor is made.
        let textView = composer.editor.textView
        composer.replaceText(with: "\n\n" + reference)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        composer.focus()
    }

    /// Where another session finds a side thread: its saved turns, for `read_session`. A
    /// quoted line, where the host looks for no `$model` or `+effort` in the question.
    /// The session is the one the thread began in, which `/new` may have replaced here since.
    /// Nil until an answer is saved; one asked before the first turn never is.
    static func btwReference(to asides: [AsideState]) -> String? {
        let turns = asides.filter {
            $0.recorded && !$0.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let first = asides.first, !first.conversation.isEmpty, !turns.isEmpty else { return nil }
        let ids = turns.map { "`\($0.id)`" }.joined(separator: ", ")
        return "> Side thread “\(BtwDrawerContent.excerpt(first.question))” from session `\(first.conversation)`. "
            + "Read it first with `read_session`, \(turns.count == 1 ? "turn" : "turns in order") \(ids)."
    }

    /// A host `query` for the side thread; surfaces any refusal inline and restores `text`.
    private func askHostBtw(
        _ name: String,
        _ args: [Any],
        restoring text: String?,
        onRestore: @escaping (String) -> Void,
        then done: (() -> Void)? = nil
    ) {
        request("query", [name] + args) { [weak self] _, error in
            guard let self else { return }
            guard let error else {
                self.btwError = nil
                done?()
                return
            }
            self.btwError = error
            if let text { onRestore(text) }
        }
    }
}
