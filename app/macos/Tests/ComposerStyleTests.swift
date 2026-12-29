import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// Settings > Editor > Composer > Style.
@MainActor
struct ComposerStyleTests {
    typealias Style = ComposerStyle

    @Test func classicKeepsTheStockGeometry() {
        #expect(Style.classic.cornerRadius == NativeSessionPaneContent.cornerRadius)
        #expect(Style.classic.verticalInset == ComposerEditorView.verticalInset)
        #expect(Style.classic.trayBottomPadding == NativeSessionPaneContent.trayBottomPadding)
        #expect(Style.classic.minEditorHeight == 44)
    }

    @Test func slimAndPillAlwaysKeepTheControlsOffTheEditor() {
        for above in [true, false] {
            #expect(!Style.pill.isUnified(controlsAboveEditor: above))
            #expect(!Style.slim.isUnified(controlsAboveEditor: above))
            #expect(Style.studio.isUnified(controlsAboveEditor: above))
            #expect(Style.line.isUnified(controlsAboveEditor: above))
            #expect(Style.classic.isUnified(controlsAboveEditor: above) == above)
        }
    }

    @Test func slimAndPillStartThinnerAndOnlyPillIsFullyRounded() {
        let font = NSFont.systemFont(ofSize: 15)
        let height = Style.slim.oneLineHeight(font: font)
        #expect(height < Style.classic.oneLineHeight(font: font))
        #expect(abs(height / 2 - Style.pill.cornerRadius) <= 1)
        #expect(Style.slim.cornerRadius < height / 2 - 4)
    }

    /// The strip's Stop ends flush with the send button under it.
    @Test func slimControlsLineUpWithTheSendButton() {
        let padding = Style.slim.controlsPadding(unified: false, below: false)
        #expect(padding.trailing == Style.slim.buttonInsets.trailing)
    }

    /// Pill has Slim's size and buttons beside the text, with the controls under it.
    @Test func pillIsSlimWithTheControlsUnderIt() {
        #expect(Style.pill.minEditorHeight == Style.slim.minEditorHeight)
        #expect(Style.pill.verticalInset == Style.slim.verticalInset)
        #expect(!Style.slim.toolbarBelow)
        let pill = ComposerPlacement(style: .pill, scale: 1, buttonsFit: true)
        #expect(pill.toolbarBelow && !pill.unified && !pill.buttonsInToolbar)
        #expect(!ComposerPlacement(style: .pill, scale: 1, buttonsFit: true, hasEditor: false).toolbarBelow)
    }

    /// The row under Pill comes and goes with the draft, which must not move the text.
    @Test func pillKeepsItsControlsRowWhileEmpty() {
        func height(_ style: Style, showsControls: Bool, hasEditor: Bool = true) -> CGFloat {
            let theme = TranscriptTheme.make(background: .black, foreground: .white)
            return NSHostingView(rootView: ComposerFrame(
                placement: ComposerPlacement(style: style, scale: 1, buttonsFit: true, hasEditor: hasEditor),
                surface: ComposerSurface(style: style, theme: theme, background: .black, focused: false),
                showsControls: showsControls, showsEditor: hasEditor
            ) {
                Color.clear.frame(height: 10)
            } leading: {
            } trailing: {
            } editor: {
                Color.clear.frame(height: 40)
            }.frame(width: 600)).fittingSize.height
        }
        #expect(height(.pill, showsControls: false) == height(.pill, showsControls: true))
        #expect(height(.slim, showsControls: false) == 40)
        // With no editor the row is laid out as Slim's is.
        #expect(height(.pill, showsControls: true, hasEditor: false) == height(.slim, showsControls: true, hasEditor: false))
        #expect(height(.pill, showsControls: false, hasEditor: false) == 0)
    }

    /// The editor view outlives a style change, so its height must follow the new inset.
    @Test func changingTheInsetReportsTheNewHeight() {
        let editor = ComposerEditorView()
        var reported: CGFloat?
        editor.onContentHeightChange = { reported = $0 }
        let before = editor.contentHeight
        editor.verticalInset = Style.slim.verticalInset
        #expect(reported == before - 2 * (ComposerEditorView.verticalInset - Style.slim.verticalInset))
        #expect(editor.textView.textContainerInset.height + ComposerEditorView.clipInset == Style.slim.verticalInset)
        #expect(editor.textView.textContainerInset.width == ComposerEditorView.horizontalInset)
    }

    /// The controls row must fit the narrowest pane, so the buttons give it their room there.
    @Test func narrowCardsMoveTheButtonsBesideTheText() {
        for style in [Style.studio, .line] {
            #expect(style.buttonsInToolbar(cardWidth: NativeSessionPaneContent.minFullCardWidth))
            #expect(!style.buttonsInToolbar(cardWidth: 328))
        }
        for style in [Style.classic, .slim, .pill] {
            #expect(!style.buttonsInToolbar(cardWidth: 700))
        }
    }

    @Test func aToolbarAloneKeepsRoomAboveIt() {
        let host = NSHostingView(rootView: ComposerStack(toolbarBelow: true, spacing: 0) {
            Color.clear.frame(height: 24).layoutValue(key: ComposerToolbarKey.self, value: true)
        })
        #expect(host.fittingSize.height == 24 + ComposerStack.loneToolbarInset)
    }

    @Test func toolbarGoesUnderEverythingElse() {
        func positions(toolbarBelow: Bool) -> [String: CGFloat] {
            var found: [String: CGFloat] = [:]
            func mark(_ name: String, height: CGFloat) -> some View {
                Color.clear.frame(height: height)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { found[name] = $0 }
            }
            let host = NSHostingView(rootView: ComposerStack(toolbarBelow: toolbarBelow, spacing: 6) {
                mark("toolbar", height: 20).layoutValue(key: ComposerToolbarKey.self, value: true)
                mark("editor", height: 40)
                mark("error", height: 10)
            })
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 82)
            let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height == 82)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return found
        }
        let above = positions(toolbarBelow: false)
        #expect(above["toolbar"] == 0 && above["editor"] == 26 && above["error"] == 72)
        let below = positions(toolbarBelow: true)
        #expect(below["editor"] == 0 && below["error"] == 46 && below["toolbar"] == 62)
    }

    /// The task prompt box has a set height: the editor takes what the toolbar leaves.
    @Test func aFillingComposerGivesTheEditorTheSpareHeight() {
        for toolbarBelow in [true, false] {
            var editorHeight: CGFloat = 0
            let host = NSHostingView(rootView: ComposerStack(
                toolbarBelow: toolbarBelow, spacing: 6, fillsHeight: true
            ) {
                Color.clear.frame(height: 24).layoutValue(key: ComposerToolbarKey.self, value: true)
                Color.clear.frame(minHeight: 40, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { editorHeight = $0 }
            })
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 132)
            let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            #expect(editorHeight == 102)
        }
    }

    @Test func buttonsAppearInExactlyOneRow() {
        for style in Style.allCases {
            let roomy = ComposerPlacement(style: style, scale: 1, buttonsFit: true)
            #expect(roomy.buttonsInToolbar == style.buttonsJoinToolbar)
            #expect(roomy.toolbarBelow == style.toolbarBelow)
            #expect(!ComposerPlacement(style: style, scale: 1, buttonsFit: false).buttonsInToolbar)
            // With the editor tucked away only the controls row is left, on no surface.
            #expect(!ComposerPlacement(style: style, scale: 1, buttonsFit: true, hasEditor: false).unified)
        }
    }

    @Test func classicLightModeUnfocusedBorderIsVisibleAndDistinguishesFocus() {
        let lightUnfocused = Style.classic.borderOpacity(focused: false, isDark: false)
        let lightFocused = Style.classic.borderOpacity(focused: true, isDark: false)
        #expect(lightUnfocused >= 0.12 && lightUnfocused <= 0.16)
        #expect(lightFocused > lightUnfocused)

        // Dark mode keeps its subtle resting hairline and distinct focus ring.
        #expect(Style.classic.borderOpacity(focused: false, isDark: true) == 0.04)
        #expect(Style.classic.borderOpacity(focused: true, isDark: true) == 0.12)
    }
}
