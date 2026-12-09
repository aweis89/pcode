import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

/// The shared floating card: where it goes beside its control, and its colors.
@Suite
struct PCodeFloatingCardTests {
    /// A screen in AppKit's y-up coordinates.
    private static let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private static let size = CGSize(width: 300, height: 200)

    private func place(
        anchor: CGRect, preferred: PCodeFloatingPlacement.Edge = .above,
        alignment: PCodeFloatingPlacement.Alignment = .leading, size: CGSize = Self.size
    ) -> PCodeFloatingPlacement.Result {
        PCodeFloatingPlacement.place(
            size: size, anchor: anchor, preferred: preferred, alignment: alignment, gap: 5, bounds: Self.screen)
    }

    @Test func sitsAboveItsControlWithAGap() {
        let anchor = CGRect(x: 100, y: 40, width: 60, height: 20)
        let result = place(anchor: anchor)
        #expect(result.edge == .above)
        #expect(result.frame.minY == anchor.maxY + 5)
        #expect(result.frame.minX == anchor.minX)
        #expect(result.frame.size == Self.size)
    }

    @Test func flipsBelowWhenThereIsNoRoomAbove() {
        let anchor = CGRect(x: 100, y: 700, width: 60, height: 20)
        let result = place(anchor: anchor)
        #expect(result.edge == .below)
        #expect(result.frame.maxY == anchor.minY - 5)
    }

    @Test func flipsAboveWhenThereIsNoRoomBelow() {
        let anchor = CGRect(x: 100, y: 50, width: 60, height: 20)
        let result = place(anchor: anchor, preferred: .below)
        #expect(result.edge == .above)
        #expect(result.frame.minY == anchor.maxY + 5)
    }

    @Test func tooTallForEitherSideTakesTheRoomierOneAndStaysOnScreen() {
        let anchor = CGRect(x: 100, y: 300, width: 60, height: 20)
        let result = place(anchor: anchor, size: CGSize(width: 300, height: 600))
        // 475pt above, 295pt below: above, pushed down to fit under the screen's top.
        #expect(result.edge == .above)
        #expect(result.frame.maxY == Self.screen.maxY)
        #expect(result.frame.minY >= Self.screen.minY)
    }

    @Test func clampsToTheScreensSides() {
        let nearRight = place(anchor: CGRect(x: 950, y: 40, width: 40, height: 20))
        #expect(nearRight.frame.maxX == Self.screen.maxX)
        let nearLeft = place(anchor: CGRect(x: -30, y: 40, width: 40, height: 20), alignment: .trailing)
        #expect(nearLeft.frame.minX == Self.screen.minX)
    }

    @Test func alignsToTheControlsCenterOrTrailingEdge() {
        let anchor = CGRect(x: 400, y: 40, width: 100, height: 20)
        #expect(place(anchor: anchor, alignment: .center).frame.midX == anchor.midX)
        #expect(place(anchor: anchor, alignment: .trailing).frame.maxX == anchor.maxX)
    }

    @Test func widerThanTheScreenStartsAtItsLeadingEdge() {
        let result = place(anchor: CGRect(x: 400, y: 40, width: 60, height: 20), size: CGSize(width: 1200, height: 100))
        #expect(result.frame.minX == Self.screen.minX)
    }

    @Test func growsFromTheEdgeNearestItsControl() {
        let anchor = CGRect(x: 100, y: 40, width: 60, height: 20)
        let above = place(anchor: anchor)
        let point = PCodeFloatingPlacement.growthAnchor(frame: above.frame, anchor: anchor, edge: .above)
        // SwiftUI's y-down unit space: the bottom edge, under the control's middle.
        #expect(point.y == 1)
        #expect(abs(point.x - (anchor.midX - above.frame.minX) / above.frame.width) < 0.0001)
        let below = PCodeFloatingPlacement.growthAnchor(frame: above.frame, anchor: anchor, edge: .below)
        #expect(below.y == 0)
    }

    // MARK: Colors

    private static let dark = PCodePickTheme.Base(
        background: PCodeRGB(red: 0.1, green: 0.1, blue: 0.11),
        foreground: PCodeRGB(red: 0.85, green: 0.85, blue: 0.85),
        palette: [6: PCodeRGB(red: 0.3, green: 0.7, blue: 0.8)])
    private static let light = PCodePickTheme.Base(
        background: PCodeRGB(red: 1, green: 1, blue: 1),
        foreground: PCodeRGB(red: 0.2, green: 0.2, blue: 0.2),
        palette: [6: PCodeRGB(red: 0.1, green: 0.5, blue: 0.6)])

    @Test func liftsTheSurfaceAwayFromTheTerminal() {
        let dark = PCodeCardPalette(base: Self.dark, border: nil)
        #expect(!dark.isLight)
        #expect(dark.surface.luminance > Self.dark.background.luminance)
        let light = PCodeCardPalette(base: Self.light, border: nil)
        #expect(light.isLight)
        #expect(light.surface.luminance < Self.light.background.luminance)
        // A small lift: still the terminal's color, not a foreign material.
        #expect(light.surface.contrast(with: Self.light.background) < 1.1)
        #expect(dark.surface.contrast(with: Self.dark.background) < 1.3)
    }

    @Test func keepsTextReadableInBothThemes() {
        for base in [Self.dark, Self.light] {
            let palette = PCodeCardPalette(base: base, border: nil)
            #expect(palette.foreground.contrast(with: palette.surface) >= PCodeCardPalette.minimumTextContrast)
            #expect(palette.secondary.contrast(with: palette.surface) >= PCodeCardPalette.minimumSecondaryContrast)
            #expect(palette.selectionText.contrast(with: palette.selection) >= PCodeCardPalette.minimumTextContrast)
            #expect(palette.accent.contrast(with: palette.surface) >= PCodeCardPalette.minimumSecondaryContrast)
            // The description column is quieter than the names.
            #expect(palette.secondary.contrast(with: palette.surface) < palette.foreground.contrast(with: palette.surface))
        }
    }

    @Test func fixesAForegroundTooFaintForTheSurface() {
        let base = PCodePickTheme.Base(
            background: PCodeRGB(red: 0.2, green: 0.2, blue: 0.2),
            foreground: PCodeRGB(red: 0.3, green: 0.3, blue: 0.3))
        let palette = PCodeCardPalette(base: base, border: nil)
        #expect(palette.foreground.contrast(with: palette.surface) >= PCodeCardPalette.minimumTextContrast)
    }

    @Test func theFocusedRowStandsOutFromTheCard() {
        for base in [Self.dark, Self.light] {
            let palette = PCodeCardPalette(base: base, border: nil)
            #expect(palette.selection != palette.surface)
            #expect(palette.selection.contrast(with: palette.surface) > 1.05)
        }
    }

    @Test func fontsAreMadeOncePerTypographySetting() {
        let first = PCodeCardFonts.current
        let second = PCodeCardFonts.current
        #expect(first == second)
        #expect(first.bodyLineHeight > 0 && first.bodyAdvance > 0)
        // The description type is smaller than the names'.
        #expect(first.nsFont(.detail).pointSize < first.nsFont(.body).pointSize)
    }

    @Test func hiddenPopoverStateMatchesReduceMotion() {
        let moving = PCodeMotion.popoverHiddenState(upward: true, reduceMotion: false)
        #expect(moving.opacity == 0 && moving.scale < 1 && moving.yOffset > 0)
        let still = PCodeMotion.popoverHiddenState(upward: true, reduceMotion: true)
        #expect(still.scale == 1 && still.yOffset == 0)
    }

    @Test func popoverTimingsStayWithinBudget() {
        #expect(PCodeMotion.popoverEnterDuration <= 0.16)
        #expect(PCodeMotion.popoverExitDuration <= 0.09)
    }

    @Test func mediumBodyAdvanceFitsMixedCaseNames() {
        let fonts = PCodeCardFonts.current
        let width = PCodeCompletionLayer.textWidth(["Makefile"], fonts: fonts)
        let measured = ("Makefile" as NSString).size(withAttributes: [.font: fonts.nsFont(.body, weight: .medium)]).width
        #expect(width >= measured)
    }

    @MainActor
    @Test func panelHandlesEscapeLocallyAndOnlyForwardsShortcutChords() throws {
        final class RecordingParent: NSWindow {
            var forwardedKeyCodes: [UInt16] = []
            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                forwardedKeyCodes.append(event.keyCode)
                return true
            }
        }

        let parent = RecordingParent(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        let panel = PCodeFloatingPanel()
        parent.addChildWindow(panel, ordered: .above)
        defer { parent.removeChildWindow(panel) }

        func keyEvent(code: UInt16, chars: String, mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
        }

        // Plain Escape is claimed by the panel and never leaks to a parent drawer or sheet.
        #expect(panel.performKeyEquivalent(with: try keyEvent(code: 53, chars: "\u{1b}")))
        #expect(parent.forwardedKeyCodes.isEmpty)

        // Plain Return is not forwarded as a parent key equivalent.
        #expect(!panel.performKeyEquivalent(with: try keyEvent(code: 36, chars: "\r")))
        #expect(parent.forwardedKeyCodes.isEmpty)

        // Shortcut chords (such as ⌘⇧K) still reach the parent window.
        #expect(panel.performKeyEquivalent(with: try keyEvent(code: 40, chars: "k", mods: [.command, .shift])))
        #expect(parent.forwardedKeyCodes == [40])
    }
}
