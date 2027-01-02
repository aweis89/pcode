import AppKit
import AVFoundation
import Foundation
import Testing
@testable import Pcode

/// Dictation's cleanup guard, draft spacing and preferences. The guard cases are real
/// recogniser and cleanup-model output from read prompts.
struct SpeechTests {
    private static let terms = [
        "Datadog", "Antigravity", "Claude Opus", "Fable", "pcode", "SSH", "gcloud", "chezmoi", "iTerm2",
        "Tango Dark", "direnv", "GitHub", "Bugbot", "Copilot", "Cursor", "Slack", "PR", "pytest",
    ]

    private func merge(_ raw: String, _ clean: String) -> String {
        SpeechGuard.merge(raw: raw, clean: clean, terms: Self.terms)
    }

    @Test func keepsTermFixes() {
        #expect(merge(
            "Antigravity is used up. It needs to run on clot opus 55, which still has credits available.",
            "Antigravity is used up. It needs to run on Claude Opus 55, which still has credits available.")
            == "Antigravity is used up. It needs to run on Claude Opus 55, which still has credits available.")
        #expect(merge(
            "Like if I make a change to I term too? Can we import that to Chesmoe?",
            "Like if I make a change to iTerm2 too? Can we import that to chezmoi?")
            == "Like if I make a change to iTerm2 too? Can we import that to chezmoi?")
        #expect(merge(
            "Tell the main thread to build out the SSH one and also the G cloud one.",
            "Tell the main thread to build out the SSH one and also the gcloud one.")
            == "Tell the main thread to build out the SSH one and also the gcloud one.")
    }

    @Test func dropsInventedWords() {
        #expect(merge("Did he re-review yet? If not, yes, market ready.",
                      "Did he re-review Datadog yet? If not, yes, market ready.")
            == "Did he re-review yet? If not, yes, market ready.")
    }

    @Test func dropsRewordingThatIsNotATermFix() {
        #expect(merge(
            "is the needs of someone to investigate because it was missing the data dog tool at the time.",
            "Is the need of someone to investigate because it was missing the Datadog tool at the time.")
            == "Is the needs of someone to investigate because it was missing the Datadog tool at the time.")
        #expect(merge("Look at the composer and figure out why it isn't submitting.",
                      "Examine the composer and determine why it fails to submit.")
            == "Look at the composer and figure out why it isn't submitting.")
    }

    @Test func neverChangesNegationsOrNumbers() {
        #expect(merge("Don't change the implementation yet.", "Change the implementation yet.")
            == "Don't change the implementation yet.")
        #expect(merge("For those 43 tickets, how many were unclear?", "For those 34 tickets, how many were unclear?")
            == "For those 43 tickets, how many were unclear?")
    }

    @Test func removesFillersRepeatsAndSpokenSymbols() {
        #expect(merge("Um, so I only, I only want a plan.", "So I only want a plan.") == "So I only want a plan.")
        #expect(merge(
            "Actually changed my dark mode to use Tango Dark, so that's probably intentional. I actually changed "
                + "my dark mode to use Tango Dark, so that's probably intentional. Perhaps store the name.",
            "Actually changed my dark mode to use Tango Dark, so that's probably intentional. Perhaps store the name.")
            == "Actually changed my dark mode to use Tango Dark, so that's probably intentional. Perhaps store the name.")
        #expect(merge("Run Pi test dash end 0 against the tests.", "Run pytest -n0 against the tests.")
            == "Run pytest -n0 against the tests.")
    }

    /// Rewrites that change meaning while looking like a term fix, symbol or repeat.
    @Test(arguments: [
        ("set the timeout to 30 set the timeout to 60", "set the timeout to 30"),
        ("make sure it does not crash make sure it does crash", "make sure it does not crash"),
        ("delete the branch now", "delete the PR now"),
        ("did he re-review it yet", "did he re-review the PR yet"),
        ("close the old branch first", "open a PR first"),
        ("plus remove the cache", "and delete the cache"),
        ("add a star to it", "add a favorite to it"),
        ("use version 1.5 here", "use version 15 here"),
        ("ship it at 5", "ship it at -5"),
        ("it works.", "it works?"),
        ("is it done?", "is it done."),
    ])
    func refusesMeaningChanges(raw: String, clean: String) {
        #expect(merge(raw, clean) == raw)
    }

    @Test func keepsHyphensAndCaseFromTheRewrite() {
        #expect(merge("I have anti-gravity $100 to $200 for P code", "I have Antigravity $100 to $200 for pcode")
            == "I have Antigravity $100 to $200 for pcode")
        #expect(merge("Dirt envy is not expected.", "direnv is not expected.") == "direnv is not expected.")
    }

    /// Recogniser and cleanup-model output for past prompts read aloud, run through the same
    /// word lists dictation uses.
    @Test(arguments: [
        // Something that isn't a word becomes the similar word or name.
        ("Should we decouple more from Ghosti?", "Should we decouple more from Ghostty?", true),
        ("Where is the Gosti fork?", "Where is the Ghostty fork?", true),
        ("Use Python instead of system Cle?", "Use Python instead of system CLI?", true),
        ("I'd prefer general gidelines here.", "I'd prefer general guidelines here.", true),
        ("Auto copy like Itom 2 does.", "Auto copy like iTerm2 does.", true),
        // Another name, an unrelated word or a real word beside it does not.
        ("Where is the Gosti fork?", "Where is the GitLab fork?", false),
        ("Merge it on GitHub first.", "Merge it on GitLab first.", false),
        ("Is anthropic used?", "Is Antigravity used?", false),
        ("Fix it in the Swift app.", "Fix it in the SwiftUI app.", false),
        ("Put it on the table.", "Put it on the Fable.", false),
        ("What did we do with canvan?", "What did we do with GitHub?", false),
        ("Is the repo public?", "Is the repository public?", false),
        ("Check that Gosti is open.", "Check that Ghostty was open.", false),
        ("Update the state in Chesmoe now.", "Update the state chezmoi now.", false),
        // People, days and acronyms are words too.
        ("Merge it on Monday.", "Merge it on Sunday.", false),
        ("Ask Paul about it.", "Ask Paula about it.", false),
        ("Check the CI run.", "Check the CD run.", false),
        ("Use AWS for this.", "Use as for this.", false),
        // Short names sound like too much.
        ("Look at the code first.", "Look at the Xcode first.", false),
        ("Use the other branch.", "Use the OAuth branch.", false),
        ("Is it done?", "iOS it done?", false),
        // Questions, prefixes and slashes carry meaning.
        ("Where is Gosti?", "Where is Ghostty.", false),
        ("List the unstaged files.", "List the staged files.", false),
        ("Use staging and/or prod.", "Use staging and prod.", false),
        ("It isn’t done.", "It wasn't done.", false),
        ("Fix it in Swift, uh, today.", "Fix it in SwiftUI today.", false),
    ])
    @MainActor func fixesNonWordsButNotRealOnes(raw: String, clean: String, accepted: Bool) {
        let english = Locale(identifier: "en_US")
        let terms = SpeechCleanup.builtInTerms
        #expect(SpeechGuard.merge(
            raw: raw, clean: clean,
            terms: terms.filter { !SpeechPreferences.isOrdinary($0, locale: english) }, listed: terms,
            unknown: SpeechPreferences.unknownWords(in: raw, locale: english)) == (accepted ? clean : raw))
    }

    @Test @MainActor func theDictionaryKnowsWordsFromNonWords() {
        let english = Locale(identifier: "en_US")
        #expect(SpeechPreferences.unknownWords(in: "I'm sure Gosti isn't on the table, it's a 2nd gidelines.", locale: english)
            == ["gosti", "gidelines"])
        // A learned fix for one of these must wait for context ("Jason" → "JSON").
        for name in ["Jason", "April", "CI", "AWS"] {
            #expect(SpeechPreferences.isOrdinary(name, locale: english))
        }
    }

    @Test func joinsVolatileTextWithASpaceWhenNeeded() {
        #expect(DictationTransaction.joined("Look at", "the composer") == "Look at the composer")
        #expect(DictationTransaction.joined("Look at ", "the composer") == "Look at the composer")
        #expect(DictationTransaction.joined("Look at", " the composer") == "Look at the composer")
        #expect(DictationTransaction.joined("Done", ", thanks") == "Done, thanks")
        #expect(DictationTransaction.joined("", "hello") == "hello")
    }

    @Test @MainActor func draftEditingChordsWaitForTheDictation() throws {
        func key(_ chars: String, _ mods: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0))
        }
        #expect(Dictation.editsDraft(try key("z", .command)))
        #expect(Dictation.editsDraft(try key("z", [.command, .shift])))
        #expect(Dictation.editsDraft(try key("v", .command)))
        #expect(Dictation.editsDraft(try key("x", .command)))
        #expect(!Dictation.editsDraft(try key("w", .command)))
        #expect(!Dictation.editsDraft(try key("k", .command)))
    }

    @Test func termsMatchWholeWordsOnly() {
        #expect(SpeechGuard.terms(in: ["prompt"], ["pr"]).isEmpty)
        #expect(SpeechGuard.terms(in: ["the", "i", "term", "2"], ["iterm2"]) == ["iterm2"])
        // A raw span that already spells the term gains nothing from the rewrite.
        #expect(merge("Open the PR list", "Open the PR page") == "Open the PR list")
    }

    @Test func fallsBackToRawForAnUnrelatedReply() {
        let raw = "Can you deal with the review comments for the active PR here?"
        #expect(merge(raw, "Sure! I'll address the review comments now.") == raw)
        #expect(merge(raw, "Dictated text: Can you deal with the review comments for the active PR here?") == raw)
    }

    @Test func spacesDictationAgainstNeighbouringWords() {
        let draft = "Investigate thefailure" as NSString
        let mid = DictationTransaction.spaced(" and check it", in: draft, replacing: NSRange(location: 15, length: 0))
        #expect(mid.text == " and check it ")
        #expect(mid.prefixLength == 1)
        #expect(mid.bodyLength == ("and check it" as NSString).length)

        let afterSpace = DictationTransaction.spaced("hello", in: "Say " as NSString, replacing: NSRange(location: 4, length: 0))
        #expect(afterSpace.text == "hello")
        #expect(DictationTransaction.spaced("   ", in: "x" as NSString, replacing: NSRange(location: 1, length: 0)).text == "")
    }

    @Test func customTermsPersistWithoutDuplicates() {
        let defaults = UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!
        let prefs = SpeechPreferences(defaults: defaults)
        #expect(prefs.addTerm("  Tango Dark "))
        #expect(!prefs.addTerm("tango dark"))
        #expect(!prefs.addTerm("   "))
        #expect(SpeechPreferences(defaults: defaults).customTerms == ["Tango Dark"])

        prefs.useBuiltInTerms = false
        #expect(prefs.terms() == ["Tango Dark"])
        prefs.useBuiltInTerms = true
        let all = prefs.terms()
        #expect(all.first == "Tango Dark")
        #expect(all.contains("GitHub"))
        #expect(Set(all.map { $0.lowercased() }).count == all.count)

        prefs.removeTerm("Tango Dark")
        #expect(SpeechPreferences(defaults: defaults).customTerms.isEmpty)
    }

    @Test func toolbarReservesRoomForTheMicrophone() {
        let without = ComposerToolbarLayout.Content(sendMode: "steering")
        var with = without
        with.showsMic = true
        let layout = ComposerToolbarLayout.make(width: 900, content: without, scale: 1)
        let base = ComposerToolbarLayout.requiredWidth(without, layout: layout, scale: 1)
        let mic = ComposerToolbarLayout.requiredWidth(with, layout: layout, scale: 1)
        #expect(mic == base + ComposerToolbarLayout.buttonSide + ComposerToolbarLayout.spacing)
    }

    /// A composer in a window, so its text view has an undo manager, with `draft` typed and
    /// `selection` selected.
    @MainActor
    private func composer(_ draft: String, selection: NSRange, id: String) -> (ComposerSession, NSWindow) {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil, launchHostID: id, existingHostID: id)
        let editor = session.editor
        editor.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        let window = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor
        editor.textView.string = draft
        editor.textView.didChangeText()
        editor.textView.setSelectedRange(selection)
        editor.textView.undoManager?.removeAllActions()
        return (session, window)
    }

    @Test @MainActor func dictationLandsAsOneUndoStep() throws {
        let (session, window) = composer("Investigate the failure", selection: NSRange(location: 23, length: 0), id: "test-dictation-undo")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView
        let undoManager = try #require(textView.undoManager)

        let transaction = DictationTransaction(textView: textView, session: session)
        transaction.show(finalized: "", volatile: " and check")
        #expect(textView.string == "Investigate the failure and check")
        transaction.show(finalized: " and check the last", volatile: " three commits")
        #expect(textView.string == "Investigate the failure and check the last three commits")
        #expect(!undoManager.canUndo)  // live text leaves no undo trail

        #expect(transaction.commit("and check the last 3 commits."))
        transaction.close()
        #expect(textView.string == "Investigate the failure and check the last 3 commits.")
        #expect(textView.selectedRange() == NSRange(location: (textView.string as NSString).length, length: 0))

        undoManager.undo()
        #expect(textView.string == "Investigate the failure")
        #expect(!undoManager.canUndo)
    }

    @Test @MainActor func cancelRestoresDraftAndSelection() throws {
        let draft = "Fix the flaky test please"
        let selected = NSRange(location: 8, length: 10)  // "flaky test"
        let (session, window) = composer(draft, selection: selected, id: "test-dictation-cancel")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView

        let transaction = DictationTransaction(textView: textView, session: session)
        transaction.show(finalized: "login", volatile: " redirect")
        #expect(textView.string == "Fix the login redirect please")
        transaction.restore()
        transaction.close()
        #expect(textView.string == draft)
        #expect(textView.selectedRange() == selected)
        #expect(textView.undoManager?.canUndo == false)
    }

    @Test @MainActor func userEditDuringDictationWins() {
        let (session, window) = composer("Hello", selection: NSRange(location: 5, length: 0), id: "test-dictation-edit")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView

        let transaction = DictationTransaction(textView: textView, session: session)
        transaction.show(finalized: "world", volatile: "")
        textView.string = "Something else entirely"
        transaction.show(finalized: "world again", volatile: "")
        #expect(!transaction.commit("world again"))
        transaction.close()
        #expect(textView.string == "Something else entirely")
    }

    @Test @MainActor func abandonUndimsTextAndDropsStaleUndo() throws {
        let (session, window) = composer("Note", selection: NSRange(location: 4, length: 0), id: "test-dictation-abandon")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView
        textView.insertText(" typed", replacementRange: textView.selectedRange())
        let undoManager = try #require(textView.undoManager)
        #expect(undoManager.canUndo)

        let transaction = DictationTransaction(textView: textView, session: session)
        transaction.show(finalized: "", volatile: "still guessing")
        transaction.abandon()
        transaction.close()
        let color = textView.textStorage?.attribute(.foregroundColor, at: textView.string.count - 1, effectiveRange: nil) as? NSColor
        #expect(color == (textView.textColor ?? .textColor))
        #expect(!undoManager.canUndo)
    }

    /// The dictated words are tinted and have their own caret, and neither outlives them.
    @Test @MainActor func dictationMarksWhereItWrites() throws {
        let draft = "Fix the test please"
        let (session, window) = composer(draft, selection: NSRange(location: 7, length: 0), id: "test-dictation-caret")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView
        func caret() -> DictationCaretView? {
            textView.subviews.compactMap { $0 as? DictationCaretView }.first
        }
        func tinted() -> [NSRange] {
            var ranges: [NSRange] = []
            let storage = textView.textStorage!
            storage.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if value != nil { ranges.append(range) }
            }
            return ranges
        }

        let transaction = DictationTransaction(textView: textView, session: session)
        let start = try #require(caret()).frame
        #expect(start.height > 0 && start.midX > 0)
        #expect(textView.hidesCaret)
        transaction.show(finalized: "flaky", volatile: " login")
        #expect(textView.string == "Fix the flaky login test please")
        #expect(tinted() == [NSRange(location: 8, length: 11)])
        #expect(try #require(caret()).frame.midX > start.midX)

        #expect(transaction.commit("flaky login"))
        transaction.close()
        #expect(tinted().isEmpty)
        #expect(caret() == nil)
        #expect(!textView.hidesCaret)
        textView.insertText(" now", replacementRange: textView.selectedRange())
        #expect(tinted().isEmpty)
    }

    /// An engine whose microphone opens at once and whose model loads when the test says so.
    @MainActor private final class SlowEngine: SpeechTranscribing {
        let events: SpeechEvents
        private var startup: Task<Void, Never>?
        private var loaded: CheckedContinuation<Void, Never>?
        private(set) var cancelled = false

        init(events: SpeechEvents) { self.events = events }

        func start() async throws {
            events.listening(true)
            let startup = Task { await withCheckedContinuation { loaded = $0 } }
            self.startup = startup
            await startup.value
        }

        /// What `finish` answers.
        var answer = "the flaky"

        func finish() async -> String {
            await startup?.value
            return answer
        }

        func cancel() async { cancelled = true; load() }

        func load() { loaded?.resume(); loaded = nil }
    }

    /// An engine for a provider that writes finished text, and may fail at the end.
    @MainActor private final class FinishedEngine: SpeechTranscribing {
        let events: SpeechEvents
        let writesFinishedText = true
        var answer: Result<String, Error> = .success("")

        init(events: SpeechEvents) { self.events = events }

        func start() async throws { events.listening(true) }
        func finish() async throws -> String { try answer.get() }
        func cancel() async {}
    }

    @MainActor private final class RecordingTarget: DictationTarget {
        let dictationTextView: NSTextView? = NSTextView()
        var settingText = false
        var toasts: [String] = []
        var submitted = 0
        func focus() {}
        func dictationToast(_ text: String, seconds: TimeInterval) { toasts.append(text) }
        func submitCurrentDraft() { submitted += 1 }
    }

    /// ⌘Return with a provider that writes finished text. That text lands as it came (cleanup
    /// would make it "Ghostty") and is sent; live text without it is only left to check.
    @Test(arguments: [
        (Result<String, AssemblyAISession.Failure>.success("Open Gosti."), true),
        (.success(""), false),
        (.failure(.unreachable), false),
    ])
    @MainActor func onlyFinishedTextIsSent(answer: Result<String, AssemblyAISession.Failure>, isSent: Bool) async throws {
        try #require(SpeechPreferences.shared.cleanup && SpeechPreferences.shared.useBuiltInTerms)
        let target = RecordingTarget()
        var engine: FinishedEngine?
        let dictation = Dictation { events in
            engine = FinishedEngine(events: events)
            return engine
        }
        dictation.begin(target)
        for _ in 0..<100 where dictation.phase != .listening { try await Task.sleep(for: .milliseconds(10)) }
        engine?.events.text("open", " Gosti")
        engine?.answer = answer.mapError { $0 }
        dictation.finish(send: true)
        for _ in 0..<1_000 where dictation.phase != .idle { try await Task.sleep(for: .milliseconds(10)) }
        let landed = target.dictationTextView?.string ?? ""
        #expect(target.submitted == (isSent ? 1 : 0))
        #expect(target.toasts.count == (isSent ? 0 : 1))
        #expect(isSent ? landed == "Open Gosti." : landed.contains("Ghostty"))
    }

    /// A provider takes only so many names, so the user's own come before the built-in list.
    @Test func theUsersNamesComeFirst() {
        let prefs = SpeechPreferences(defaults: UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!)
        prefs.addTerm("Tango Dark")
        prefs.addCorrection(heard: "zorblat", meant: "Zorblatt", contextual: false)
        #expect(prefs.namesByImportance().prefix(2) == ["Tango Dark", "Zorblatt"])
        #expect(Set(prefs.namesByImportance()) == Set(prefs.listedNames()))
    }

    @Test @MainActor func wordsSpokenBeforeTheModelLoadsStillLand() async throws {
        let cleanup = SpeechPreferences.shared.cleanup
        SpeechPreferences.shared.cleanup = false
        defer { SpeechPreferences.shared.cleanup = cleanup }
        let (session, window) = composer("Fix test", selection: NSRange(location: 3, length: 0), id: "test-dictation-early")
        defer { session.stop(); window.contentView = nil }
        var engine: SlowEngine?
        let dictation = Dictation { events in
            engine = SlowEngine(events: events)
            return engine
        }
        func wait(for phase: Dictation.Phase) async throws {
            for _ in 0..<100 where dictation.phase != phase { try await Task.sleep(for: .milliseconds(10)) }
            #expect(dictation.phase == phase)
        }

        dictation.begin(session)
        try await wait(for: .listening)  // while the model is still loading
        dictation.finish()
        #expect(dictation.phase == .finishing)
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.editor.textView.string == "Fix test")
        engine?.load()
        try await wait(for: .idle)
        #expect(session.editor.textView.string == "Fix the flaky test")

        // Words that only appear while finishing survive an engine that then gives up.
        dictation.begin(session)
        try await wait(for: .listening)
        engine?.answer = ""
        dictation.finish()
        engine?.events.text("again", "")
        engine?.load()
        try await wait(for: .idle)
        #expect(session.editor.textView.string == "Fix the flaky again test")

        // The first use downloads the model: nothing was heard, so the draft comes back.
        dictation.begin(session)
        try await wait(for: .listening)
        dictation.finish()
        engine?.events.listening(false)
        #expect(dictation.phase == .idle)
        #expect(session.toast != nil)
        #expect(session.editor.textView.string == "Fix the flaky again test")

        // Cancelling while it loads puts everything back.
        dictation.begin(session)
        try await wait(for: .listening)
        dictation.cancel()
        try await Task.sleep(for: .milliseconds(50))
        #expect(engine?.cancelled == true)
        #expect(session.editor.textView.string == "Fix the flaky again test")
        #expect(!session.editor.textView.hidesCaret)
    }

    // MARK: Spoken commands

    /// What Apple's recogniser wrote for these commands, read aloud.
    @Test(arguments: [
        ("Slash by the way, why is the build slow?", "/btw why is the build slow?"),
        ("Slash side why is the build slow?", "/side why is the build slow?"),
        ("Slash compact.", "/compact"),
        ("Um, slash compact.", "/compact"),
        ("Forward slash compact.", "/compact"),
        ("/Compact.", "/compact"),
        ("Slash work tree finish.", "/worktree finish"),
        ("Slash MCP enable all.", "/mcp enable-all"),
        ("Slash effort x high.", "/effort xhigh"),
        ("Slash rename fix the login.", "/rename fix the login"),
        ("Slash skill GitHub PR review.", "/skill:github-pr-review"),
        ("Slash GitHub PR review.", "/skill:github-pr-review"),
        ("Slash compact Keep the API decisions. Drop the rest.", "/compact Keep the API decisions. Drop the rest."),
    ])
    func spokenCommandsBecomeCommands(heard: String, line: String) {
        #expect(SpeechCommand.commandLine(in: heard, catalog: Self.commands) == line)
    }

    @Test(arguments: [
        "Slash the budget in half.", "Compact the session.", "Slash", "",
        "The slash compact command is slow.",
        "Slash commands are broken.",  // `/commands` takes nothing
        "Slash effort high is too slow.",
        "Slash all right.",
    ])
    func ordinaryDictationStaysText(heard: String) {
        #expect(SpeechCommand.commandLine(in: heard, catalog: Self.commands) == nil)
    }

    private static let commands = CommandCatalog(snapshot: .init(commands: [
        SlashCommand("/btw", "", aliases: ["/side"], freeArguments: true),
        SlashCommand("/compact", "", freeArguments: true),
        SlashCommand("/worktree", "", arguments: ["status", "merge", "finish"]),
        SlashCommand("/mcp", "", arguments: ["list", "enable", "enable-all"], freeArguments: true),
        SlashCommand("/effort", "", arguments: ["low", "high", "xhigh"]),
        SlashCommand("/rename", "", freeArguments: true),
        SlashCommand("/skill:github-pr-review", "", freeArguments: true),
    ]))

    /// The command is a separate undo step, so one ⌘Z gives the words back.
    @Test @MainActor func undoBringsBackTheSpokenWords() {
        let (session, window) = composer("", selection: NSRange(location: 0, length: 0), id: "test-dictation-command")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView
        let transaction = DictationTransaction(textView: textView, session: session)
        transaction.show(finalized: "Slash", volatile: " help")
        #expect(transaction.isWholeDraft)
        #expect(transaction.commit("Slash help.", as: "/help"))
        transaction.close()
        #expect(textView.string == "/help")
        #expect(textView.undoManager?.groupsByEvent == true)
        textView.undoManager?.undo()
        #expect(textView.string == "Slash help.")
        textView.undoManager?.undo()
        #expect(textView.string.isEmpty)

        textView.insertText("Notes: ", replacementRange: textView.selectedRange())
        let later = DictationTransaction(textView: textView, session: session)
        later.show(finalized: "slash help", volatile: "")
        #expect(!later.isWholeDraft)
        later.restore()
        later.close()
    }

    @Test func microphoneAudioIsAMonoCopy() throws {
        guard #available(macOS 26.0, *) else { return }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var samples = (0..<64).map { Float($0) }  // two interleaved channels
        let copy = try samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return try #require(Microphone.mono(&list, format: format))
        }
        samples[62] = -1  // Core Audio reuses its buffer
        #expect(copy.frameLength == 32)
        #expect(copy.floatChannelData![0][5] == 10)
        #expect(copy.floatChannelData![0][31] == 62)
    }

    /// A Bluetooth headset sends exact zeros until it is really listening.
    @Test func onlyExactSilenceIsNoSound() throws {
        guard #available(macOS 26.0, *) else { return }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
        buffer.frameLength = 32
        for i in 0..<32 { buffer.floatChannelData![0][i] = 0 }
        #expect(!SpeechInput.hasSound(buffer))
        buffer.floatChannelData![0][31] = 1e-6
        #expect(SpeechInput.hasSound(buffer))
    }

    // MARK: Learning from corrections

    private static let dictatedDraft = "Please update the state in Shezmoi and ask fable first"

    private func watch(_ draft: String = dictatedDraft, from start: Int = 7) -> DictationWatch {
        DictationWatch(baseline: draft, dictated: NSRange(location: start, length: (draft as NSString).length - start))
    }

    private func type(_ watch: inout DictationWatch, _ drafts: String...) -> DictationWatch.Offer? {
        var offer: DictationWatch.Offer?
        for draft in drafts { offer = watch.update(draft) }
        return offer
    }

    @Test func fixingADictatedWordIsOffered() {
        var watch = watch()
        let offer = type(
            &watch,
            "Please update the state in  and ask fable first",
            "Please update the state in ch and ask fable first",
            "Please update the state in chezmoi and ask fable first")
        #expect(offer == .pair(heard: "Shezmoi", meant: "chezmoi"))
        #expect(DictationSuggestionChip.question(.pair(heard: "Shezmoi", meant: "chezmoi"))
            == "Always write “chezmoi” for “Shezmoi”?")
    }

    @Test func twoFixesInARowAreTwoOffers() {
        var watch = watch()
        #expect(type(&watch, "Please update the state in chezmoi and ask fable first")
            == .pair(heard: "Shezmoi", meant: "chezmoi"))
        // Typing after the dictation, then fixing capitals, without answering the first offer.
        #expect(type(&watch, "Please update the state in chezmoi and ask fable first thanks") == nil)
        #expect(type(&watch, "Please update the state in chezmoi and ask Fable first thanks") == .term("Fable"))
    }

    @Test func multiWordMishearingsAreOffered() {
        var watch = watch("The get up token is valid", from: 0)
        #expect(type(&watch, "The GitHub token is valid") == .pair(heard: "get up", meant: "GitHub"))
    }

    @Test func rewritesAndEditsElsewhereAreNotOffered() {
        var rewritten = watch()
        #expect(type(&rewritten, "Please do something completely different with all of the things here first") == nil)
        var typedBefore = watch()
        #expect(type(&typedBefore, "Kindly update the state in Shezmoi and ask fable first") == nil)
        var changedMind = watch("Set the timeout to 30 and do not retry", from: 0)
        #expect(type(&changedMind, "Set the timeout to 60 and do not retry") == nil)
        #expect(type(&changedMind, "Set the timeout to 60 and do retry") == nil)
        var punctuation = watch("Ship it now", from: 0)
        #expect(type(&punctuation, "Ship it now.") == nil)
    }

    @Test func alwaysOnCorrectionsSwapWholeWordsAndKeepPunctuation() {
        let corrections = [
            SpeechCorrection(heard: "Shezmoi", meant: "chezmoi", contextual: false),
            SpeechCorrection(heard: "get up", meant: "GitHub", contextual: true),
        ]
        #expect(SpeechCorrections.apply("Update (Shezmoi), then shezmoi. The get up token", corrections)
            == "Update (chezmoi), then chezmoi. The get up token")
        #expect(SpeechCorrections.apply("Shezmoist things", corrections) == "Shezmoist things")
        #expect(SpeechCorrections.apply("Shezmoi's file.\n  Next  line", corrections) == "chezmoi's file.\n  Next  line")
        // Heard words never match across a sentence break.
        let twoWords = [SpeechCorrection(heard: "dirt envy", meant: "direnv", contextual: false)]
        #expect(SpeechCorrections.apply("Dirt envy; dirt. Envy", twoWords) == "direnv; dirt. Envy")
    }

    /// Edits that are the user changing their words, not fixing a mishearing.
    @Test(arguments: [
        ("the cat sat", "the big cat sat"),
        ("so um yes ok", "so yes ok"),
        ("a cat", "a a cat"),
        ("please fix it", "please repair it"),
        ("is able to", "is unable to"),
        ("see the repo now", "see the repos now"),
        ("hello there", "hi there friend"),
        ("the cat sat", "The cat sat"),
        ("Done. the cat sat", "Done. The cat sat"),
        ("Fix The bug", "Fix the bug"),
    ])
    func ordinaryEditsAreNotOffered(draft: String, edited: String) {
        var watch = watch(draft, from: 0)
        #expect(type(&watch, edited) == nil)
    }

    @MainActor private func match(_ raw: String, _ prefs: SpeechPreferences? = nil) -> SpeechNames.Result {
        let prefs = prefs
            ?? SpeechPreferences(defaults: UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!)
        return SpeechNames.apply(
            raw, names: prefs.listedNames(),
            unknown: SpeechPreferences.unknownWords(in: raw, locale: Locale(identifier: "en_US")))
    }

    /// Real recogniser output, matched against the list everyone starts with.
    @Test(arguments: [
        ("Should we decouple more from Ghosti?", "Should we decouple more from Ghostty?"),
        ("Is it Gosti's scroll, or Gosti?", "Is it Ghostty's scroll, or Ghostty?"),
        ("Auto copy like Itom 2? Or iterm 2 itself.", "Auto copy like iTerm2? Or iTerm2 itself."),
        ("Can you use cubactyl for that?", "Can you use kubectl for that?"),
        ("Do giglab first, then giglab two.", "Do GitLab first, then GitLab two."),
        ("The Dejango app runs on Versell.", "The Django app runs on Vercel."),
        ("Open Gosti\nthen  close the Ghostys.", "Open Ghostty\nthen  close the Ghosttys."),
        // Real words, names heard right, forms of a name, other names and odd words all stay.
        ("Put it on the table in the cloud.", nil),
        ("Ghostty and GitHub are open, Jira isn't.", nil),
        ("Those PRs and IPs use WebP.", nil),
        ("Compare the npms and the clis.", nil),
        ("It runs dockerized on Monday, says Paul.", nil),
        ("Run npx, open the webhook and restart sshd.", nil),
        ("Podman and two kubelets, asked Pandya.", nil),
        ("The webapp uses preact, nvim and two readmes.", nil),
        ("The reent and the reep.", nil),
        ("Those reassimable parts cost $15 at 2nd and/or 3rd, $gosti.", nil),
        ("", nil),
    ])
    @MainActor func swapsNonWordsForTheClosestName(raw: String, fixed: String?) {
        #expect(match(raw).text == fixed ?? raw)
    }

    @Test func matchingLeavesATieAlone() {
        func apply(_ names: [String], unknown: Set<String> = ["gitxab"], known: Set<String> = []) -> String {
            SpeechNames.apply("open gitxab", names: names, unknown: unknown, known: known).text
        }
        #expect(apply(["GitLab", "GitHab"]) == "open gitxab")
        #expect(apply(["GitLab"]) == "open GitLab")
        #expect(apply(["GitLab"], unknown: []) == "open gitxab")
        #expect(apply(["GitLab"], known: ["gitxab"]) == "open gitxab")
    }

    /// Fixing a name once also fixes the next way it is misheard.
    @Test @MainActor func aLearnedNameIsMatchedToo() {
        let prefs = SpeechPreferences(defaults: UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!)
        #expect(match("deploy it to Netlafee", prefs).text == "deploy it to Netlafee")
        prefs.learn(heard: "Netlifigh", meant: "Netlify")
        #expect(match("deploy it to Netlafee", prefs).text == "deploy it to Netlify")
        // The correction keeps working without the term.
        prefs.removeTerm("Netlify")
        #expect(match("deploy it to Netlify", prefs).text == "deploy it to Netlify")
        prefs.addTerm("Srinath Rao")
        #expect(match("ask Srinath Rao today", prefs).text == "ask Srinath Rao today")
        prefs.useBuiltInTerms = false
        #expect(match("open Gosti", prefs).text == "open Gosti")
    }

    /// Undoing a wrong swap keeps the word that was heard, and never teaches "npm" → "npz".
    @Test @MainActor func undoingASwapTeachesTheHeardWord() {
        let matched = match("run npz now")
        #expect(matched == .init(text: "run npm now", heard: ["npm": "npz"]))
        func offer(_ edited: String) -> DictationWatch.Offer? {
            var watch = DictationWatch(
                baseline: matched.text, dictated: NSRange(location: 0, length: 11), swaps: matched.heard)
            return watch.update(edited)
        }
        #expect(offer("run npz now") == .term("npz"))
        #expect(offer("run nginx now") == .pair(heard: "npz", meant: "nginx"))
    }

    @Test @MainActor func learnedNamesJoinTheCustomTerms() {
        let prefs = SpeechPreferences(defaults: UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!)
        // An invented name: macOS's dictionary knows real ones on some Macs.
        #expect(!prefs.learn(heard: "Kalendarvy", meant: "Calendvy"))
        #expect(prefs.learn(heard: "clot sonnet", meant: "Claude Sonnet"))
        // Listed already, in its own capitals, or an ordinary word.
        prefs.learn(heard: "Gosti", meant: "ghostty")
        prefs.learn(heard: "gidelines", meant: "guidelines")
        prefs.learn(heard: "wear", meant: "Where")
        #expect(prefs.customTerms == ["Calendvy", "Claude Sonnet"])
        #expect(prefs.corrections.count == 5)

        // A learned name fixes what isn't a word, but never takes over a real one.
        func merge(_ raw: String, _ clean: String) -> String {
            SpeechGuard.merge(
                raw: raw, clean: clean, terms: prefs.soundAlikeNames(), listed: prefs.terms(),
                unknown: SpeechPreferences.unknownWords(in: raw, locale: Locale(identifier: "en_US")),
                corrections: prefs.corrections)
        }
        #expect(merge("Send the Calendvi link.", "Send the Calendvy link.") == "Send the Calendvy link.")
        #expect(merge("Add it to my calendar.", "Add it to my Calendvy.") == "Add it to my calendar.")
        #expect(prefs.soundAlikeNames().contains("chezmoi"))
    }

    @Test func respellingsAreOfferedAsTerms() {
        var spaced = watch("use git hub now", from: 0)
        #expect(type(&spaced, "use github now", "use GitHub now") == .term("GitHub"))
    }

    @Test func aFixStaysOnOfferWhileTypingElsewhere() {
        var watch = watch("in Shezmoi now", from: 0)
        #expect(type(&watch, "in chezmoi now") == .pair(heard: "Shezmoi", meant: "chezmoi"))
        #expect(type(&watch, "in chezmoi now ok") == nil)
        #expect(watch.movedOn)
        // Reworking the fixed word itself is not "elsewhere".
        var reworked = self.watch("in Shezmoi now", from: 0)
        _ = type(&reworked, "in chezmoi now")
        #expect(type(&reworked, "in Shezmoi now") == nil)
        #expect(!reworked.movedOn)
    }

    @Test func learnedWordsAreNotSoundAlikeTargets() {
        #expect(SpeechGuard.merge(raw: "throw the ball over there", clean: "there the ball over there", terms: [])
            == "throw the ball over there")
    }

    @Test func settingATermReplacesItsOtherCapitalisation() {
        let prefs = SpeechPreferences(defaults: UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!)
        prefs.addTerm("fable")
        prefs.setTerm("Fable")
        #expect(prefs.customTerms == ["Fable"])
    }

    @Test func contextualCorrectionsNeedTheRewriteToProposeThem() {
        let corrections = [SpeechCorrection(heard: "get up", meant: "GitHub", contextual: true)]
        let raw = "The get up token is valid. I get up early."
        #expect(SpeechGuard.merge(raw: raw, clean: "The GitHub token is valid. I get up early.", terms: [], corrections: corrections)
            == "The GitHub token is valid. I get up early.")
        // Without the saved pair the same rewrite is refused: the words are too far apart.
        #expect(SpeechGuard.merge(raw: raw, clean: "The GitHub token is valid. I get up early.", terms: ["GitHub"]) == raw)
    }

    @Test func correctionsPersistAndReplaceByHeardWords() {
        let defaults = UserDefaults(suiteName: "PCodeSpeechTests-\(UUID().uuidString)")!
        let prefs = SpeechPreferences(defaults: defaults)
        prefs.addCorrection(heard: "Shezmoi", meant: "chezmoy", contextual: false)
        prefs.addCorrection(heard: "shezmoi", meant: "chezmoi", contextual: false)
        prefs.addCorrection(heard: "same", meant: "Same", contextual: true)  // nothing to swap
        let reloaded = SpeechPreferences(defaults: defaults)
        #expect(reloaded.corrections == [SpeechCorrection(heard: "shezmoi", meant: "chezmoi", contextual: false)])
        // A learned word is not a term: as one it could replace any sound-alike.
        reloaded.useBuiltInTerms = false
        #expect(reloaded.terms().isEmpty)
        reloaded.removeCorrection(reloaded.corrections[0])
        #expect(SpeechPreferences(defaults: defaults).corrections.isEmpty)
    }

    @Test @MainActor func ordinaryWordsMakeACorrectionContextual() {
        #expect(SpeechPreferences.isOrdinary("get up"))
        #expect(!SpeechPreferences.isOrdinary("Shezmoi"))
    }

    @Test @MainActor func fixingADictatedWordInTheComposerShowsTheOffer() async throws {
        let draft = "Update the state in Chesmoe now"
        let (session, window) = composer(draft, selection: NSRange(location: 0, length: 0), id: "test-dictation-offer")
        defer { session.stop(); window.contentView = nil }
        let textView = session.editor.textView
        let dictation = Dictation.shared
        let delay = Dictation.offerDelay
        Dictation.offerDelay = 0.05
        defer { Dictation.offerDelay = delay; dictation.dismissSuggestion() }

        dictation.watchForCorrections(in: session, dictated: NSRange(location: 0, length: (draft as NSString).length))
        textView.insertText("chezmoi", replacementRange: (draft as NSString).range(of: "Chesmoe"))
        #expect(dictation.suggestion == nil)  // not until the edit rests
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(dictation.suggestion?.offer == .pair(heard: "Chesmoe", meant: "chezmoi"))
        #expect(dictation.suggestion?.sessionID == ObjectIdentifier(session))

        // Sending (the draft empties) ends the offer.
        session.clearDraft()
        #expect(dictation.suggestion == nil)
    }

    @Test func elapsedTimeFormats() {
        #expect(DictationBar.elapsed(0) == "0:00")
        #expect(DictationBar.elapsed(65.4) == "1:05")
    }

    // MARK: Waveform

    @Test func envelopeRisesFastAndFallsSlowly() {
        let rise = DictationMeter.envelope(previous: 0, input: 1)
        let fall = 1 - DictationMeter.envelope(previous: 1, input: 0)
        #expect(rise > 0.5 && rise < 1)
        #expect(fall > 0 && fall < rise / 2)
        #expect(DictationMeter.envelope(previous: 0.4, input: 0.4) == 0.4)
        #expect(DictationMeter.envelope(previous: 0, input: 7) <= 1)  // input clamped
        // Silence decays to (nearly) flat within about a second of samples.
        var level: Float = 1
        for _ in 0..<40 { level = DictationMeter.envelope(previous: level, input: 0) }
        #expect(level < 0.001)
    }

    @Test @MainActor func meterSmoothsAndTracksInterval() {
        let meter = DictationMeter()
        meter.push(1, at: 10)
        #expect(meter.levels.count == DictationMeter.sampleCount)
        #expect(meter.levels.last == DictationMeter.attack)
        meter.push(0, at: 10.05)
        #expect(meter.levels.last! > 0.5)  // released slowly
        #expect(meter.interval > 1.0 / 40)  // eased toward the measured 50 ms
        #expect(meter.lastPushAt == 10.05)
        meter.reset()
        #expect(meter.levels.allSatisfy { $0 == 0 })
        #expect(meter.lastPushAt == 0)
    }

    @Test func intervalIgnoresGapsAndBursts() {
        let current: CFTimeInterval = 0.025
        #expect(DictationMeter.updatedInterval(current, measured: 5) <= current + (0.1 - current) * 0.2 + 1e-9)
        #expect(DictationMeter.updatedInterval(current, measured: 0) >= current + (1.0 / 120 - current) * 0.2 - 1e-9)
        #expect(DictationMeter.updatedInterval(current, measured: current) == current)
    }

    @Test func gainLiftsSpeechAndGatesNoise() {
        #expect(DictationWaveform.gain(0) == 0)
        #expect(DictationWaveform.gain(0.1) == 0)  // below the noise floor
        #expect(abs(DictationWaveform.gain(1) - 1) < 1e-6)
        #expect(DictationWaveform.gain(5) <= 1.000_001)
        for level: Float in [0.42, 0.5] {
            let height = DictationWaveform.gain(level)
            #expect(height >= 0.6 && height <= 0.8, "speech at \(level) drew \(height)")
        }
        #expect(DictationWaveform.gain(0.3) < DictationWaveform.gain(0.5))
    }

    @Test func edgeTaperIsAWindow() {
        #expect(DictationWaveform.edgeTaper(0.5) == 1)
        #expect(DictationWaveform.edgeTaper(0.25) == 1)
        #expect(abs(DictationWaveform.edgeTaper(0) - 0.3) < 1e-9)
        #expect(abs(DictationWaveform.edgeTaper(1) - 0.3) < 1e-9)
        #expect(abs(DictationWaveform.edgeTaper(0.1) - DictationWaveform.edgeTaper(0.9)) < 1e-9)
        #expect(DictationWaveform.edgeTaper(0.05) < DictationWaveform.edgeTaper(0.1))
        #expect(DictationWaveform.edgeTaper(-1) == DictationWaveform.edgeTaper(0))
        #expect(DictationWaveform.waveAttenuation(0.5) == 1)
        #expect(DictationWaveform.waveAttenuation(0) < 0.01)
        #expect(DictationWaveform.waveAttenuation(1) < 0.01)
    }

    @Test func scrollGlidesBetweenSamples() {
        #expect(DictationWaveform.scrollPhase(elapsed: 0, interval: 0.025) == 0)
        #expect(abs(DictationWaveform.scrollPhase(elapsed: 0.0125, interval: 0.025) - 0.5) < 1e-9)
        #expect(DictationWaveform.scrollPhase(elapsed: 3, interval: 0.025) == 1)
        #expect(DictationWaveform.scrollPhase(elapsed: -1, interval: 0.025) == 0)
        #expect(DictationWaveform.scrollPhase(elapsed: 1, interval: 0) == 1)
        // The end of one scroll is the start of the next: bar i+1 at phase 1 sits where bar i
        // lands at phase 0 after the push shifts everything down one index.
        let pitch: CGFloat = 5.5
        for index in 0..<10 {
            #expect(DictationWaveform.barCenter(index: index + 1, phase: 1, pitch: pitch)
                == DictationWaveform.barCenter(index: index, phase: 0, pitch: pitch))
        }
        #expect(DictationWaveform.barCenter(index: 0, phase: 1, pitch: pitch) < 0)
        #expect(abs(DictationWaveform.interpolate(from: 0.2, to: 0.6, phase: 0.5) - 0.4) < 1e-6)
        #expect(DictationWaveform.interpolate(from: 0.2, to: 0.6, phase: 2) == 0.6)
    }

    @Test func waveformStylePersists() {
        let suite = "PCodeSpeechTests.waveformStyle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SpeechPreferences(defaults: defaults).waveformStyle == .bars)
        SpeechPreferences(defaults: defaults).waveformStyle = .wave
        #expect(SpeechPreferences(defaults: defaults).waveformStyle == .wave)
        defaults.set("bogus", forKey: SpeechPreferences.Key.waveformStyle)
        #expect(SpeechPreferences(defaults: defaults).waveformStyle == .bars)
    }
}
