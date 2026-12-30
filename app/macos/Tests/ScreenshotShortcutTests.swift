import AppKit
import Testing
@testable import Pcode

/// The global Take Screenshot shortcut, with the capture itself stood in for.
@MainActor
struct ScreenshotShortcutTests {
    private let shot = PastedImage.Pasted(reference: "/tmp/shot.png", savedPath: nil, unsendable: nil)

    private func pane(id: String? = "shot", drafts: DraftStore? = nil) -> SessionPane {
        let composer = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001",
            history: PromptHistory(drafts: drafts))
        return SessionPane(composer: composer, directory: "/tmp", projectPath: "/tmp", sessionID: id)
    }

    private func workspace(_ panes: [SessionPane] = []) throws -> Workspace {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        workspace.resources.panes = panes
        workspace.selected = panes.first?.id
        return workspace
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

    @Test func moveOnlyTheFreshCopyAndLeaveBothOlderDraftsAlone() throws {
        let source = pane()
        let busy = pane(id: nil), empty = pane(id: nil)
        let panes = [source, busy, empty]
        defer { panes.forEach { $0.composer.stop() } }
        let workspace = try workspace(panes)
        busy.composer.insert("unrelated draft")
        let file = PastedImage.pastesDirectory.appendingPathComponent("paste-test.png")
        let picture = PastedImage.Pasted(reference: PastedImage.reference(file), savedPath: file, unsendable: nil)
        let composer = source.composer
        composer.insertPasted([picture])
        composer.insert("keep this 👋")
        let original = composer.editor.textView.string
        composer.insertScreenshots([picture])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        workspace.window = window
        defer { workspace.window = nil }
        #expect(!workspace.moveFreshScreenshot())
        window.contentView = composer.editor
        #expect(window.makeFirstResponder(composer.editor.textView))
        #expect(workspace.moveFreshScreenshot())
        #expect(workspace.selectedPane === empty)
        #expect(composer.editor.textView.string == original)
        #expect(busy.composer.editor.textView.string == "unrelated draft")
        #expect(empty.composer.editor.textView.images.map(\.file) == [file])
        #expect(empty.composer.movableScreenshot == nil)
        #expect(composer.movableScreenshot == nil)
    }

    @Test func movingTheOnlyPictureLeavesJustOneRecoverableDraft() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = pane(drafts: DraftStore(directory: dir))
        let target = pane(id: nil, drafts: DraftStore(directory: dir))
        defer { source.composer.stop(); target.composer.stop() }
        let workspace = try workspace([source, target])
        let file = PastedImage.pastesDirectory.appendingPathComponent("paste-test.png")
        source.composer.insertPasted([.init(reference: PastedImage.reference(file), savedPath: file, unsendable: nil)])
        let image = try #require(source.composer.editor.textView.images.first)
        workspace.moveImage(image, from: source.composer)
        #expect(source.composer.editor.textView.string.isEmpty)
        #expect(target.composer.editor.textView.images.count == 1)
        target.composer.history.send(target.composer.editor.textView.string)
        #expect(DraftStore(directory: dir).load().isEmpty)
    }

    @Test func typingDisarmsTheShortcutButLeavesTheThumbnail() throws {
        let source = pane()
        defer { source.composer.stop() }
        let file = PastedImage.pastesDirectory.appendingPathComponent("paste-test.png")
        source.composer.insertScreenshots([.init(reference: PastedImage.reference(file), savedPath: file, unsendable: nil)])
        #expect(source.composer.movableScreenshot != nil)
        source.composer.insert("explain this")
        #expect(source.composer.movableScreenshot == nil)
        #expect(source.composer.editor.textView.images.count == 1)
    }

    @Test func aShotJoinsTheDraftWithoutReplacingSelectedText() async throws {
        let pane = pane()
        defer { pane.composer.stop() }
        let workspace = try workspace([pane])
        let text = pane.composer.editor.textView
        text.string = "look here"
        text.setSelectedRange(NSRange(location: 0, length: 9))
        pane.inspectorState.isOpen = true
        pane.inspectorState.isExpanded = true
        workspace.detailSize = CGSize(width: 600, height: 800)

        let shortcut = ScreenshotShortcut()
        shortcut.isReady = { true }
        shortcut.capture = { [shot] in $0(shot) }
        shortcut.workspace = { workspace }
        shortcut.press()
        try await settle()
        #expect(text.string.hasPrefix("look here "))
        #expect(pane.composer.editor.textView.string.contains("/tmp/shot.png"))
        // Too narrow for both: the inspector would cover the composer.
        #expect(!pane.inspectorState.isOpen)
    }

    @Test func cancellingLeavesPcodeWhereItIsAndASecondPressWaits() async throws {
        let shortcut = ScreenshotShortcut()
        var captures: [@Sendable (PastedImage.Pasted?) -> Void] = []
        var fronted = 0
        shortcut.isReady = { true }
        shortcut.capture = { captures.append($0) }
        shortcut.workspace = { fronted += 1; return nil }
        shortcut.press()
        shortcut.press()
        #expect(captures.count == 1)
        captures[0](nil)
        try await settle()
        #expect(fronted == 0)
        shortcut.press()
        #expect(captures.count == 2)
    }

    @Test func withoutPermissionNothingIsCapturedAndTheNextPressTriesAgain() {
        let shortcut = ScreenshotShortcut()
        var asked = 0
        shortcut.isReady = { asked += 1; return false }
        shortcut.capture = { _ in Issue.record("captured without permission") }
        shortcut.press()
        shortcut.press()
        #expect(asked == 2)
    }

    @Test func withNoSessionOpenTheShotsWaitForTheNextOne() async throws {
        let workspace = try workspace()
        let shortcut = ScreenshotShortcut()
        shortcut.isReady = { true }
        shortcut.capture = { [shot] in $0(shot) }
        shortcut.workspace = { workspace }
        shortcut.press()
        try await settle()
        shortcut.press()
        try await settle()

        let pane = pane()
        defer { pane.composer.stop() }
        workspace.resources.panes = [pane]
        workspace.selected = pane.id
        try await settle()
        #expect(pane.composer.editor.textView.string.components(separatedBy: "/tmp/shot.png").count == 3)
        // Delivered once: choosing it again adds nothing.
        workspace.selected = nil
        workspace.selected = pane.id
        try await settle()
        #expect(pane.composer.editor.textView.string.components(separatedBy: "/tmp/shot.png").count == 3)
    }
}
