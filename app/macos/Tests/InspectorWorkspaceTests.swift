import AppKit
import Foundation
import Testing
@testable import Pcode

/// The Inspector follows the workspace the session's host reports, not the folder the pane
/// was opened in.
@MainActor
struct InspectorWorkspaceTests {
    /// A main checkout with a linked worktree on its own branch, one committed change ahead.
    private struct Checkouts {
        let root: URL
        let main: URL
        let worktree: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("pcode-workspace-\(UUID().uuidString)", isDirectory: true)
            main = root.appendingPathComponent("main", isDirectory: true)
            worktree = main.appendingPathComponent(".worktrees/feature", isDirectory: true)
            try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
            try git(["init", "-b", "main"], in: main)
            try "one\n".write(to: main.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            try git(["add", "a.txt"], in: main)
            try commit("initial", in: main)
            try git(["worktree", "add", "-b", "feature", worktree.path], in: main)
            try "two\n".write(to: worktree.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
            try git(["add", "b.txt"], in: worktree)
            try commit("feature", in: worktree)
        }

        private func commit(_ message: String, in directory: URL) throws {
            try git(["-c", "user.email=test@example.com", "-c", "user.name=Test",
                     "-c", "core.hooksPath=/dev/null", "commit", "-m", message], in: directory)
        }

        private func git(_ arguments: [String], in directory: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "git \(arguments)")
        }
    }

    private func edit(_ callID: String, path: String) -> HostEvent {
        .editCompleted(callID: callID, parentCallID: "", path: path, operation: "edit",
                       patch: "@@ -1 +1 @@\n-x\n+y", added: 1, removed: 1, truncated: false)
    }

    @Test(arguments: [nil, "saved-session"])
    func branchDiffFollowsTheReportedWorktree(resuming sessionID: String?) async throws {
        let checkouts = try Checkouts()
        defer { try? FileManager.default.removeItem(at: checkouts.root) }
        let composer = ComposerSession(
            directory: checkouts.main.path, resumeSessionID: sessionID,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { composer.stop() }
        let pane = SessionPane(composer: composer, directory: checkouts.main.path, sessionID: sessionID)
        let changes = pane.changesStore
        changes.setActiveScope(.branch, triggerRefresh: false)
        await changes.refreshGit()
        #expect(changes.branchFiles.isEmpty)

        composer.receive("session_state", [["workspace": checkouts.worktree.path]], [:])

        #expect(changes.sessionDirectory == checkouts.worktree.path)
        #expect(pane.filesStore.sessionDirectory == checkouts.worktree.path)
        // The move itself refreshes the Branch scope on show.
        let deadline = Date().addingTimeInterval(10)
        while !changes.hasLoadedGit, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(changes.branchFiles.map(\.path) == ["b.txt"])

        // A later state without a workspace keeps the last one.
        composer.receive("session_state", [["workspace": ""]], [:])
        #expect(changes.sessionDirectory == checkouts.worktree.path)
    }

    @Test func editsRecordedBeforeTheMoveResolveInTheNewWorkspace() {
        let store = SessionChangesStore(sessionDirectory: "/repo")
        store.apply(.history([
            edit("relative", path: "src/a.swift"),
            edit("absolute", path: "/repo/.worktrees/w/src/a.swift"),
            edit("outside", path: "/repo/src/a.swift"),
        ]))
        store.apply(.editPreview(callID: "live", path: "src/b.swift", text: "@@ -1 +1 @@\n-x\n+y", kind: "edit"))

        store.setSessionDirectory("/repo/.worktrees/w")

        let byPath = Dictionary(uniqueKeysWithValues: store.sessionFiles.map { ($0.path, $0) })
        #expect(Set(byPath.keys) == ["src/a.swift", "/repo/src/a.swift", "src/b.swift"])
        // Newest first, though two of them shared a row before the move.
        #expect(store.sessionFiles.map(\.path) == ["src/b.swift", "/repo/src/a.swift", "src/a.swift"])
        #expect(byPath["src/a.swift"]?.absolutePath == "/repo/.worktrees/w/src/a.swift")
        #expect(byPath["src/a.swift"]?.callIDs == ["relative", "absolute"])
        #expect(byPath["src/b.swift"]?.absolutePath == "/repo/.worktrees/w/src/b.swift")
        #expect(store.singleEdit(for: "absolute")?.path == "src/a.swift")
        #expect(store.sessionStreamEdits.map(\.callIDs) == [["relative"], ["absolute"], ["outside"], ["live"]])

        // The moved preview still settles.
        store.apply(.editPreview(callID: "live", path: "", text: "", kind: "edit"))
        #expect(!store.sessionFiles.contains { $0.path == "src/b.swift" })
    }

    @Test func filesStoreMovesReadsBuffersAndALoadedTree() throws {
        let checkouts = try Checkouts()
        defer { try? FileManager.default.removeItem(at: checkouts.root) }
        let store = InspectorFilesStore(sessionDirectory: checkouts.main.path)
        store.followReads = false
        for path in ["a.txt", "b.txt"] {
            store.apply(.toolStarted(callID: path, parentCallID: "", name: "read_file", detail: path,
                                     command: "", purpose: ""))
        }
        let opened = try #require(store.openFile(path: "a.txt"))
        store.updateText("unsaved\n", for: opened.path)

        store.updateSessionDirectory(checkouts.worktree.path)
        #expect(store.treeEntries.isEmpty)  // Never shown, so not read.
        #expect(store.recentlyReadPaths == ["b.txt", "a.txt"].map {
            checkouts.worktree.appendingPathComponent($0).standardizedFileURL.path
        })
        #expect(store.activeBuffer?.path == opened.path)
        #expect(store.activeBuffer?.isDirty == true)
        #expect(store.activeBuffer?.displayPath == opened.path)  // Outside the workspace now.

        store.refreshTree()
        #expect(store.treeEntries.map(\.name) == ["a.txt", "b.txt"])
        store.updateSessionDirectory(checkouts.main.path)
        #expect(store.treeEntries.map(\.name) == ["a.txt"])
    }

    @Test func followingReadsStaysOnAFileTheUserOpened() throws {
        let checkouts = try Checkouts()
        defer { try? FileManager.default.removeItem(at: checkouts.root) }
        let store = InspectorFilesStore(sessionDirectory: checkouts.worktree.path)
        let saved = UserDefaults.standard.object(forKey: InspectorFilesStore.followReadsKey)
        defer { UserDefaults.standard.set(saved, forKey: InspectorFilesStore.followReadsKey) }
        store.followReads = true
        func read(_ name: String) {
            store.apply(.toolStarted(callID: UUID().uuidString, parentCallID: "", name: "read_file", detail: name,
                                     command: "", purpose: ""))
        }
        func shown() -> String? { store.activeBuffer?.basename }

        read("a.txt")
        #expect(shown() == "a.txt")
        read("b.txt")
        #expect(shown() == "b.txt")

        // A link, or a tab picked by hand, holds.
        store.openFile(path: "a.txt")
        read("b.txt")
        #expect(shown() == "a.txt")
        // Closing it goes back to the followed file, and on from there.
        store.closeFile(path: try #require(store.activeFilePath))
        #expect(shown() == "b.txt")
        read("a.txt")
        #expect(shown() == "a.txt")
        store.selectFile(path: try #require(store.activeFilePath))
        read("b.txt")
        #expect(shown() == "a.txt")
        // Editing the followed file makes it the user's, saved or not.
        store.closeFile(path: try #require(store.activeFilePath))
        read("a.txt")
        let edited = try #require(store.activeFilePath)
        store.updateText("mine\n", for: edited)
        #expect(store.saveFile(path: edited))
        read("b.txt")
        #expect(shown() == "a.txt")
        // Turning it on again moves on.
        store.followReads = true
        read("b.txt")
        #expect(shown() == "b.txt")
    }

    @Test func showPanelZoomsNarrowSplitAndClearsBtwAndPicker() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        func makePane(_ id: String) -> SessionPane {
            let composer = ComposerSession(
                directory: "/tmp", resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
            return SessionPane(composer: composer, directory: "/tmp", projectPath: "/tmp", sessionID: id)
        }
        let first = makePane("first"), second = makePane("second")
        defer { first.composer.stop(); second.composer.stop() }
        workspace.resources.panes = [first, second]
        workspace.detailSize = CGSize(width: 1100, height: 800)
        workspace.select(first)
        workspace.addSessionColumn(second)
        #expect(workspace.sessionSplit.isSplit && !workspace.sessionSplit.zoomed)

        second.composer.openBtw(thread: "t1", focusInput: false)
        workspace.showingDirectoryPicker = true
        workspace.spaceLayout.activate(.board)

        workspace.showPanel(.gui, of: second)
        // `SessionColumns` runs this on appear/change; the zoom must keep the panel open.
        workspace.closeInspectorsWithoutRoom()

        #expect(workspace.selected == second.id)
        #expect(workspace.spaceLayout.visible.contains(.sessions))
        #expect(!workspace.showingDirectoryPicker)
        #expect(workspace.sessionSplit.zoomed)
        #expect(!second.composer.btwDrawer.isOpen)
        #expect(second.inspectorState.isOpen && second.inspectorState.activeTab == .gui)
    }

    @Test func expandedInspectorResignsHiddenComposerAndRestoresFocus() {
        let composer = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { composer.stop() }
        let pane = SessionPane(composer: composer, directory: "/tmp", projectPath: "/tmp", sessionID: "expanded-focus")

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let container = NSView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        composer.editor.frame = CGRect(x: 0, y: 0, width: 400, height: 80)
        container.addSubview(composer.editor)
        window.contentView = container

        let textView = composer.editor.textView
        #expect(window.makeFirstResponder(textView))
        #expect(window.firstResponder === textView)

        // Expanding over the conversation resigns the hidden composer so keystrokes cannot leak.
        let resigned = InspectorExpandedFocus.resignHiddenConversationFocus(for: pane)
        #expect(resigned)
        #expect(window.firstResponder !== textView)
        #expect(!(window.firstResponder is ComposerTextView))

        // Un-expanding restores focus when nothing inside the inspector took it.
        InspectorExpandedFocus.restoreConversationFocusIfAppropriate(for: pane, previouslyResigned: resigned)
        #expect(window.firstResponder === textView)

        // If the user focused a control inside the inspector, neither resign nor restore steals it.
        let inspectorField = NSTextView(frame: CGRect(x: 0, y: 100, width: 200, height: 24))
        inspectorField.isEditable = true
        container.addSubview(inspectorField)
        #expect(window.makeFirstResponder(inspectorField))
        #expect(!InspectorExpandedFocus.resignHiddenConversationFocus(for: pane))
        #expect(window.firstResponder === inspectorField)
        InspectorExpandedFocus.restoreConversationFocusIfAppropriate(for: pane, previouslyResigned: true)
        #expect(window.firstResponder === inspectorField)
    }

    @Test func escapeMonitorHandlesHiddenComposerWhenExpandedButYieldsToInspectorEditors() {
        let hiddenComposer = ComposerTextView(frame: .zero)
        #expect(hiddenComposer.isEditable)

        // When expanded over the composer, Escape still dismisses the expanded inspector.
        #expect(InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: hiddenComposer,
            allowInTextView: false,
            allowInWebView: true,
            allowInHiddenComposer: true
        ))

        // When not expanded (e.g. narrow overlay where composer stays visible), composer keeps Escape.
        #expect(!InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: hiddenComposer,
            allowInTextView: false,
            allowInWebView: true,
            allowInHiddenComposer: false
        ))

        // Editable text inputs inside the inspector (browser URL bar, search/agent draft) keep Escape
        // unless a transient popover like the file-list dropdown sits above them.
        let inspectorEditor = NSTextView(frame: .zero)
        inspectorEditor.isEditable = true
        #expect(!InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: inspectorEditor,
            allowInTextView: false,
            allowInWebView: true,
            allowInHiddenComposer: true
        ))
        #expect(InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: inspectorEditor,
            allowInTextView: true,
            allowInWebView: true,
            allowInHiddenComposer: true
        ))

        // Non-editable views and window-level focus allow Escape to un-expand.
        let readOnly = NSTextView(frame: .zero)
        readOnly.isEditable = false
        #expect(InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: readOnly,
            allowInTextView: false,
            allowInWebView: true,
            allowInHiddenComposer: true
        ))
        #expect(InspectorEscapeMonitor.shouldHandleEscape(
            firstResponder: nil,
            allowInTextView: false,
            allowInWebView: true,
            allowInHiddenComposer: true
        ))
    }
}
