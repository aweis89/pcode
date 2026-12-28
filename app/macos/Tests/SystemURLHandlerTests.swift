import AppKit
import Testing

@testable import Pcode

@MainActor
@Suite struct SystemURLHandlerTests {
    private let id = "ffd251fd-0f7b-43f1-8777-84e673947c3c"

    @Test func readsSpacesAndSessionsAndNothingElse() throws {
        func destination(_ text: String) throws -> SystemURLHandler.Destination? {
            SystemURLHandler.destination(from: try #require(URL(string: text)))
        }
        #expect(try destination("pcode://space/Board") == .space(.board))
        #expect(try destination("pcode://session/\(id)") == .session(id))
        #expect(try destination("PCODE://Session/\(id)/") == .session(id))
        for bad in [
            "pcode://space/nowhere", "pcode://session", "pcode://session/", "pcode://session/a/b",
            "pcode://session/..", "pcode://session/%2E%2E%2Fetc", "pcode://connect?token=t",
            "https://session/\(id)",
        ] {
            #expect(try destination(bad) == nil, "\(bad)")
        }
    }

    @Test func transcriptsLinkToSessionsButNotToOtherAppURLs() {
        let typography = TypographySnapshot(
            style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let text = TranscriptMarkdown.attributedString(
            forProse: "See [Fix login](pcode://session/\(id)) or [the board](pcode://space/board).",
            typography: typography, theme: theme)
        func link(_ label: String) -> URL? {
            let range = (text.string as NSString).range(of: label)
            return text.attribute(.link, at: range.location, effectiveRange: nil) as? URL
        }
        #expect(link("Fix login") == URL(string: "pcode://session/\(id)"))
        #expect(link("the board") == nil)
    }

    @Test func aLinkBeforeTheWindowExistsWaitsForIt() throws {
        let handler = SystemURLHandler()
        handler.workspaceModeEnabled = { true }
        handler.workspace = { nil }
        handler.open(try #require(URL(string: "pcode://session/\(id)")))
        #expect(handler.pending == .session(id))

        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        var shown: [SystemURLHandler.Destination] = []
        handler.workspace = { workspace }
        handler.show = { destination, _ in shown.append(destination) }
        handler.flushPending()
        handler.flushPending()
        #expect(shown == [.session(id)] && handler.pending == nil)
    }

    @Test func opensByIDOrAPrefixOnlyOneSessionHas() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        workspace.resources.activePresentations = { [weak workspace] in [workspace].compactMap { $0 } }
        let root = Paths.normalize("/tmp/session-link-\(UUID())")
        let ids = ["zz-linked-one-1", "zz-linked-one-2", "zz-linked-two"]
        let panes = ids.enumerated().map { index, id in
            let hostID = "cafe100\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: id)
        }
        defer { for pane in panes { pane.composer.stop() } }
        workspace.resources.panes = panes

        #expect(workspace.openLinkedSession("zz-linked-one-2") === panes[1])
        #expect(workspace.selectedPane === panes[1])
        #expect(workspace.openLinkedSession("zz-linked-t") === panes[2])
        // Two sessions start with it, it is too short, or nothing has it.
        for missing in ["zz-linked-one", "zz-li", "zz-linked-three"] {
            #expect(workspace.openLinkedSession(missing) == nil)
        }
        #expect(workspace.selectedPane === panes[2])
    }
}
