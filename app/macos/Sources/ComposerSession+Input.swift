import AppKit
import Foundation

/// The composer's editing helpers: history recall and drafts (`PromptHistory`),
/// image paste and drop (`PastedImage`), the `/` and `@` menu
/// (`ComposerCompletion`), and the `@` file picker (`TerminalPicker`).
extension ComposerSession {
    /// The dictation log keeps what became of dictated words.
    func noteDictationSent(_ text: String) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { DictationLog.shared.sent(text, from: self) }
    }

    /// Hook the text view up once, when it is made.
    func wireInput(_ textView: ComposerTextView) {
        textView.isMenuOpen = { [weak self] in self?.completion.isOpen ?? false }
        textView.onTextChange = { [weak self, weak textView] text, caret in
            guard let self else { return }
            if self.freshScreenshot != nil { self.freshScreenshot = nil }
            self.updateDraftIndicators(for: text)
            // Dictation ends on an edit it didn't make, and afterwards watches for corrections.
            if Thread.isMainThread {
                let programmatic = self.settingText
                MainActor.assumeIsolated {
                    Dictation.shared.draftChanged(in: self, text: text, programmatic: programmatic)
                }
            }
            // Vi normal-mode edits (`x`, `p`, `u`) never open the menu.
            guard !self.settingText, textView?.viInserting ?? true else { return }
            self.completion.update(text: text, caret: caret.location)
        }
        textView.onCaretMove = { [weak self] in
            // As prompt_toolkit: moving the caret re-reads what is around it.
            guard let self, !self.settingText, self.completion.isOpen else { return }
            self.completion.update(text: textView.string, caret: textView.selectedRange().location)
        }
        textView.onPasteImage = { [weak self] board in self?.pasteImage(from: board) ?? false }
        textView.onImagesChange = { [weak self] images in self?.draftImages = images }
        textView.canShowLines = { [weak self] in self?.canShowLines($0) ?? false }
        textView.onLinesChange = { [weak self] references in
            guard let self else { return }
            // Those already shown stay as they are: only a new one needs its file read.
            self.draftLines = references.map { reference in
                self.draftLines.first { $0.reference == reference } ?? self.readLines(reference)
            }
        }
        textView.dictationTarget = self
        textView.onDictationKey = { [weak self] event, keyEquivalent in
            guard let self, Thread.isMainThread else { return false }
            return MainActor.assumeIsolated {
                Dictation.shared.handleKey(event, in: self, keyEquivalent: keyEquivalent)
            }
        }
        textView.onViLeaderPending = { [weak self] in self?.showLeaderHint() }
        textView.onViLeaderCancel = { [weak self] in self?.dismissLeaderToast() }
        textView.onViLeader = { [weak self] key in self?.runLeaderShortcut(key) }
        textView.onViModeChange = { [weak self, weak textView] mode in
            guard let self else { return }
            self.setViMode(textView?.vi?.mode)
            if mode != .insert, self.completion.isOpen { self.completion.dismiss() }
        }
        if viMode != textView.vi?.mode { setViMode(textView.vi?.mode) }
        startDraftTimer()
        // Quitting closes no pane, so without this the last `interval` of typing is lost.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.saveDrafts() }
    }

    // MARK: Vi leader

    func showLeaderHint() {
        showToast("Leader: " + ViLeaderBindings.hint(ViLeaderBindings.load()))
    }

    /// The key after the vi leader: its `bindings.json` target, as the terminal runs it.
    func runLeaderShortcut(_ key: String) {
        guard let target = ViLeaderBindings.load()[key] else {
            showToast("Leader \(key) is unbound.")
            return
        }
        switch target {
        case "@send-mode": cycleSendMode()
        case "@model": openModelPicker()
        case "@effort-up": adjustEffort(1)
        case "@effort-down": adjustEffort(-1)
        case "@tasks": togglePlan()
        case "@copy": submit("/copy")
        case "@previous-session": submit("/attach -")
        case "@side-threads": toggleBtw()
        case "@next-side-thread": _ = nextBtwThread()
        case let action where action.hasPrefix("@"):
            showToast("\(action) has no counterpart in the app.")
        default:
            // A slash command, routed as one typed in the composer, leaving the draft alone.
            submit(target)
        }
    }

    // MARK: History and drafts

    /// Up (-1) or Down (+1) at the composer's edge: the previous or next entry, keeping
    /// what was typed. False at either end, so the caret just moves.
    func recall(_ delta: Int) -> Bool {
        guard let textView else { return false }
        let current = textView.string
        guard let text = delta < 0 ? history.up(current: current) : history.down(current: current) else {
            return false
        }
        replaceText(with: text)
        return true
    }

    /// A fresh destination may not have mounted its editor yet. Keep the original
    /// intact if another draft appeared or the destination cannot take the text.
    func moveDraft(to destination: ComposerSession) {
        guard !isSubmitting, !destination.isSubmitting,
              !BlankPane.hasDraft(destination.editor.textView.string) else { return }
        // Carry the mode, never a branch or path from the old project. The setter
        // ignores overrides in linked checkouts and outside Git.
        // Nor a worktree where there is no commit to start one from: every start would fail.
        if worktreeChoice == .new, case .noCommits = ProjectRepository.inspect(destination.directory) {
            destination.worktreeChoice = .automatic
        } else {
            destination.worktreeChoice = worktreeChoice
        }
        if destination.comparedModels.isEmpty {
            destination.comparedModels = comparedModels
            comparedModels = []
        }
        guard let textView, BlankPane.hasDraft(textView.string) else { return }
        let selection = textView.selectedRange()
        destination.replaceText(with: textView.string)
        destination.editor.textView.setSelectedRange(selection)
        if Thread.isMainThread {
            MainActor.assumeIsolated { DictationLog.shared.moved(from: self, to: destination) }
        }
        clearDraft()
    }

    /// Replace the whole draft, caret at the end, without opening the completion menu.
    func replaceText(with text: String) {
        guard textView != nil else { return }
        settingText = true
        editor.replaceText(with: text)
        settingText = false
        completion.close()
    }

    /// Write unsent text to draft files (`drafts.py`'s format and directory), if it
    /// changed since the last save: every `DraftStore.interval`, and when the pane
    /// stops showing the composer.
    func saveDrafts() {
        guard let textView else { return }
        let text = textView.string
        guard text != lastDraftText else { return }
        lastDraftText = text
        history.saveDrafts(current: text)
    }

    private func startDraftTimer() {
        draftTimer?.invalidate()
        let timer = Timer(timeInterval: DraftStore.interval, repeats: true) { [weak self] _ in
            self?.saveDrafts()
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        draftTimer = timer
    }

    // MARK: Pasting images

    /// ⌘V with an image (and no text) on the pasteboard, or a dropped file or image:
    /// save it and name it at the caret. False when the pasteboard holds neither.
    /// When `notifyIfEmpty` is true (explicit `+ → Paste Image`), show the same empty-clipboard
    /// toast as `/paste-image` instead of failing silently.
    @discardableResult
    func pasteImage(from board: NSPasteboard, notifyIfEmpty: Bool = false) -> Bool {
        guard PastedImage.canPaste(board) else {
            if notifyIfEmpty { showToast("The clipboard holds no image.") }
            return false
        }
        PastedImage.paste(from: board) { [weak self] pasted in
            DispatchQueue.main.async { self?.insertPasted(pasted) }
        }
        return true
    }

    /// Interactive macOS screenshot, named at the caret like a pasted image.
    /// Cancelling (Esc) inserts nothing.
    func takeScreenshot() {
        guard Self.screenRecordingReady() else { return }
        PastedImage.takeScreenshot { [weak self] pasted in
            DispatchQueue.main.async {
                guard let self else { return }
                if let pasted { self.insertScreenshots([pasted]) } else { self.focus() }
            }
        }
    }

    static let screenRecordingAskedKey = "PCodeScreenshotAskedScreenRecording"
    static let screenRecordingNoticeOffKey = "PCodeScreenshotScreenRecordingNoticeOff"

    /// Whether to capture now. Without Screen Recording, `screencapture` gets only
    /// the desktop and Pcode's own windows, so ask: the system prompt the first
    /// time (macOS shows it once per app), then an alert that opens the Screen
    /// Recording pane, which the user can silence. macOS caches the answer per
    /// process, so a fresh grant reads as off until relaunch; "Capture Anyway"
    /// still works then, since `screencapture` checks for itself.
    static func screenRecordingReady(defaults: UserDefaults = .standard) -> Bool {
        if CGPreflightScreenCaptureAccess() || defaults.bool(forKey: screenRecordingNoticeOffKey) { return true }
        if !defaults.bool(forKey: screenRecordingAskedKey) {
            defaults.set(true, forKey: screenRecordingAskedKey)
            // Shows the system prompt (asynchronously) and lists Pcode in the pane.
            if CGRequestScreenCaptureAccess() { return true }
            return false
        }
        let alert = NSAlert()
        alert.messageText = "Allow Pcode to capture other apps?"
        alert.informativeText = "Without Screen Recording access, screenshots show only the desktop and Pcode's "
            + "own windows. Turn on Pcode in System Settings › Privacy & Security › Screen Recording; "
            + "macOS may ask you to reopen Pcode afterwards."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Capture Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        // The global shortcut asks from another app: take the keyboard, then give it back to be captured.
        let front = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModalOnUserScreen()
        if response != .alertFirstButtonReturn, let front, front != .current { front.activate() }
        if alert.suppressionButton?.state == .on { defaults.set(true, forKey: screenRecordingNoticeOffKey) }
        switch response {
        case .alertFirstButtonReturn:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            return false
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func insertPasted(_ pasted: [PastedImage.Pasted]) {
        if pasted.isEmpty {
            showToast("The clipboard holds no image.")
            return
        }
        guard insertPasted(pasted, into: editor.textView) else { return }
        // Not in `insertPasted(_:into:)`: `/btw` sends only the path.
        if state.imageInput == false, pasted.contains(where: { $0.unsendable == nil && $0.isImage }) {
            showToast("\(state.model) does not accept images. Switch models before sending to have it seen.", seconds: 5)
        }
        focus()
    }

    /// Take a picture out of the draft, as its × does.
    func removeDraftImage(_ file: URL) {
        textView?.removeImages(of: file)
        focus()
    }

    /// Empty the composer. `undoable` (Ctrl+C) goes through the text system, so ⌘Z
    /// brings the text back; a send just resets it.
    func clearDraft(undoable: Bool = false) {
        editor.clearText(undoable: undoable)
        if !undoable { pickedSnippets = [:] }
    }

    /// Put `text` into the draft at the caret (the inspector's "insert into composer").
    func insert(_ text: String) {
        let textView = editor.textView
        textView.insertText(text, replacementRange: textView.selectedRange())
        focus()
    }

    /// Name `reference` at the caret, ready for more words. `snippet` is what a diff showed of it.
    func addLines(_ reference: LineReference, snippet: LineSnippet?) {
        let textView = editor.textView
        pickedSnippets[reference] = snippet
        let caret = textView.selectedRange()
        let text = textView.string as NSString
        let before = text.substring(to: caret.location)
        let after = text.substring(from: NSMaxRange(caret))
        let space = before.last.map { $0.isWhitespace || "([{".contains($0) } ?? true ? "" : " "
        let end = after.first?.isWhitespace == true ? "" : " "
        textView.insertText(space + reference.text + end, replacementRange: caret)
        // Named already, it is no change to the draft, but its code may differ now.
        if let index = draftLines.firstIndex(where: { $0.reference == reference }) {
            draftLines[index] = readLines(reference)
        }
        focus()
    }

    /// Its file is there, or a diff showed its lines (the file may be deleted).
    private func canShowLines(_ reference: LineReference) -> Bool {
        pickedSnippets[reference] != nil || LineSnippet.isReadable(reference.file(in: referenceDirectory()))
    }

    func readLines(_ reference: LineReference) -> ReferencedLines {
        ReferencedLines(
            reference: reference,
            snippet: pickedSnippets[reference] ?? LineSnippet(reference, in: referenceDirectory()))
    }

    /// Take a line reference out of the draft, as its × does.
    func removeDraftLines(_ reference: LineReference) {
        textView?.removeLines(reference)
        focus()
    }

    /// Name `pasted` at `textView`'s caret, shared with the `/btw` side chat's input.
    /// False when there was no image to name.
    func insertPasted(_ pasted: [PastedImage.Pasted], into textView: NSTextView) -> Bool {
        if pasted.isEmpty {
            showToast("The clipboard holds no image.")
            return false
        }
        for item in pasted {
            if let why = item.unsendable {
                // As pcode: warn and insert nothing, rather than a path the model can't see.
                showToast(why, seconds: 5)
                continue
            }
            let caret = textView.selectedRange()
            let before = (textView.string as NSString).substring(to: caret.location)
            textView.insertText(PastedImage.insertion(item.reference, before: before), replacementRange: caret)
        }
        return true
    }

    // MARK: Completion

    /// A session's `session_state` arrived: save its catalog for the next first frame,
    /// and complete from it live from now on.
    func catalogChanged(_ session: [String: Any]) {
        guard var snapshot = CommandCatalog.Snapshot(sessionState: session) else { return }
        // While `startup_pending` is true the host sends `models: []` to avoid importing
        // provider SDKs early; preserve our cached models so pre-attach ⌘L stays populated.
        if snapshot.models.isEmpty, !completion.catalog.snapshot.models.isEmpty {
            snapshot.models = completion.catalog.snapshot.models
        }
        if snapshot.teams.isEmpty, session["teams"] == nil, !completion.catalog.snapshot.teams.isEmpty {
            snapshot.teams = completion.catalog.snapshot.teams
        }
        let excludedCommands = isConductor ? CommandCatalog.conductorExcludedCommands : []
        if snapshot != completion.catalog.snapshot || completion.catalog.excludedCommands != excludedCommands {
            completion.catalog = CommandCatalog(snapshot: snapshot, excludedCommands: excludedCommands)
            refreshBtwCompletionCatalog()
            if let text = textView?.string { updateDraftIndicators(for: text) }
            let store = catalogStore
            let workspace = (session["workspace"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? directory
            let updateLast = !isConductor
            DispatchQueue.global(qos: .utility).async { store.save(snapshot, workspace: workspace, updateLast: updateLast) }
        }
    }

    /// Put a menu row into the draft.
    func take(_ row: ComposerCompletion.Row) {
        guard let textView else { return }
        completion.take(row, into: textView)
    }

    /// A row was clicked.
    func takeRow(_ index: Int) {
        if let row = completion.row(index) { take(row) }
        focus()
    }

    /// Where a menu row's replaced text starts, in the composer card's coordinates.
    /// `leadingOffset` is the editor's x-origin inside the composer frame (past any leading `+` button).
    func menuAnchorX(leadingOffset: CGFloat = 0) -> CGFloat? {
        guard let row = completion.rows.first, let textView else { return nil }
        guard let origin = textView.characterOrigin(at: row.range.location) else { return nil }
        let inEditor = editor.convert(origin, from: textView).x
        return inEditor + leadingOffset
    }

    /// Close shortcut for the `@` file picker, following any user rebinding of `Insert File`.
    static func filePickerCloseChord(
        shortcuts: ShortcutStore = .shared
    ) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        guard let shortcut = shortcuts.shortcut(for: .insertFile) else { return nil }
        return (shortcut.key, shortcut.modifierFlags)
    }

    // MARK: The @ file picker

    /// The workspace's files in a searchable list; the pick is named at the caret
    /// (replacing an `@fragment` being typed there).
    /// Shown as a popover off the editor; already up, it closes instead.
    func openFilePicker() {
        if let open = filePicker {
            open.cancel()
            return
        }
        if revealComposerIfHiddenFor(.file) { return }
        guard !justDismissed(files: true), let files = completion.files else { return }
        completion.close()
        let paths = files.paths
        let picker = TerminalPicker()
        picker.closeChord = Self.filePickerCloseChord()
        picker.onClosed = { [weak self, weak picker] in
            guard let self, self.filePicker === picker else { return }
            self.filePicker = nil
            if self.popoverRefocuses { DispatchQueue.main.async { self.focus() } }
        }
        picker.showLocal(Self.filePickerList(paths, loaded: files.isLoaded)) { [weak self] id, _ in
            guard let self, let id else { return }
            self.insertReference(FileIndex.Item(path: id))
        }
        filePicker = picker
    }

    /// The picker's list, in `pcode.pick_ui.payload`'s shape.
    static func filePickerList(_ paths: [String], loaded: Bool) -> [String: Any] {
        [
            "title": "Files",
            "header": "",
            "empty": loaded ? "No files match." : "Listing the workspace…",
            "selected": NSNull(),
            "query": "",
            "match": "fuzzy",
            "custom": NSNull(),
            "items": paths.map { path -> [String: Any] in
                let name = (path as NSString).lastPathComponent
                return ["id": path, "label": path, "detail": "", "marker": "", "depth": 0,
                        // Casefolded, as `PickItem.texts` sends them: the matcher folds only the query.
                        "search": [PickMatch.casefold(name), PickMatch.casefold(path)], "confirm": ""]
            },
            "actions": [[String: Any]](),
            "hints": [
                ["key": "↩", "label": "Insert reference", "keep": true],
                ["key": "esc", "label": "Cancel", "keep": true],
            ],
        ]
    }

    func insertReference(_ item: FileIndex.Item) {
        guard let textView else { return }
        Self.insertReference(item, into: textView)
        completion.close()
    }

    /// Name `item` at `textView`'s caret, replacing an `@fragment` being typed there.
    /// Shared with the `/btw` side chat's own input.
    static func insertReference(_ item: FileIndex.Item, into textView: NSTextView) {
        let text = textView.string
        let caret = textView.selectedRange()
        if caret.length == 0, let token = FileIndex.activeToken(in: text, caret: caret.location) {
            textView.insertText(item.insertion, replacementRange: token.range)
        } else {
            let before = (text as NSString).substring(to: caret.location)
            let space = before.isEmpty || before.last!.isWhitespace ? "" : " "
            textView.insertText(space + item.insertion, replacementRange: caret)
        }
    }
}
