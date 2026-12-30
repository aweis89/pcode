import AppKit
import Testing
@testable import Pcode

/// The global Take Screenshot shortcut, with the capture itself stood in for.
@MainActor
struct ScreenshotShortcutTests {
    private let shot = PastedImage.Pasted(reference: "/tmp/shot.png", savedPath: nil, unsendable: nil)

    private func pane() -> SessionPane {
        let composer = ComposerSession(
            directory: "/tmp", resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        return SessionPane(composer: composer, directory: "/tmp", projectPath: "/tmp", sessionID: "shot")
    }

    private func workspace(_ panes: [SessionPane] = []) throws -> Workspace {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        workspace.resources.panes = panes
        workspace.selected = panes.first?.id
        return workspace
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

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
