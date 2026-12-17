import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

/// The shared floating card: where it goes beside its control, and its colors.
@Suite(.serialized)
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

    @Test func hoveringDoesNotFollowRowsScrollingUnderAStationaryPointer() {
        let pointer = PCodeCardPointer()
        let initial = CGPoint(x: 50, y: 10)
        let next = CGPoint(x: 50, y: 11)
        pointer.reset(to: initial)
        #expect(!pointer.moved(to: initial))
        #expect(pointer.moved(to: next))
        #expect(!pointer.moved(to: next))
        pointer.reset(to: initial)
        #expect(!pointer.moved(to: initial))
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

    /// Menus highlight in the Mac's accent colour, as other macOS menus do, whatever the
    /// terminal palette's cyan is; pcode's own `selected` style still wins.
    @Test func theFocusedRowAndCheckmarkUseTheSystemAccent() {
        let blue = PCodeRGB(red: 0.0, green: 0.48, blue: 1.0)
        let graphite = PCodeRGB(red: 0.55, green: 0.55, blue: 0.57)
        for base in [Self.dark, Self.light] {
            for accent in [blue, graphite] {
                let palette = PCodeCardPalette(base: base, border: nil, systemAccent: accent)
                let mix = palette.isLight ? 0.16 : 0.24
                #expect(palette.selection == palette.surface.mixed(with: accent, mix))
                #expect(palette.selection.contrast(with: palette.surface) > 1.05)
                #expect(palette.selectionText.contrast(with: palette.selection) >= PCodeCardPalette.minimumTextContrast)
                #expect(palette.accent.contrast(with: palette.surface) >= PCodeCardPalette.minimumSecondaryContrast)
            }
            let styled = PCodeCardPalette(
                base: base, border: nil, style: PCodePickStyle(selected: graphite), systemAccent: blue)
            #expect(styled.selection == styled.surface.mixed(with: graphite, styled.isLight ? 0.16 : 0.24))
        }
        // The resolved accent is a real colour in both appearances.
        #expect(PCodeCardPalette.systemAccent(isLight: true) != nil)
        #expect(PCodeCardPalette.systemAccent(isLight: false) != nil)
    }

    @Test func cardRowsReadTheirDescriptionToVoiceOver() {
        #expect(PCodeCardAccessibility.label("/help", "List available commands") == "/help, List available commands")
        #expect(PCodeCardAccessibility.label("Makefile", "") == "Makefile")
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

    // MARK: Controller lifecycle, ⌘W, mouseDown & palette edge cases

    @MainActor
    private func makeHostWindow() -> (window: NSWindow, anchor: NSView) {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 500, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        let anchor = NSView(frame: NSRect(x: 80, y: 40, width: 100, height: 24))
        window.contentView?.addSubview(anchor)
        return (window, anchor)
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    @Test func rapidShowThenCancelDoesNotOpenAZombieCard() async {
        let (window, anchor) = makeHostWindow()
        defer { window.orderOut(nil) }
        let controller = PCodeFloatingCardController()
        controller.anchor = anchor
        controller.update(content: AnyView(Text("Hello").frame(width: 120, height: 40)))
        controller.update(content: nil)
        await drainMainQueue()
        await drainMainQueue()
        #expect(!controller.isOpen)
        #expect(controller.panelForTesting?.isVisible != true)
    }

    @MainActor
    @Test func closeCommandClosesTheFloatingCardAndSingleActiveCardHolds() async {
        let (window, anchor) = makeHostWindow()
        defer { window.orderOut(nil) }
        let first = PCodeFloatingCardController()
        first.anchor = anchor
        var firstDismissed = 0
        first.onDismiss = { firstDismissed += 1 }
        first.update(content: AnyView(Text("First").frame(width: 140, height: 50)))
        await drainMainQueue()
        #expect(first.isOpen)
        let firstPanel = first.panelForTesting
        #expect(firstPanel != nil)
        #expect(firstPanel?.appearance != nil)

        // Opening a second card dismisses the first so two never stack.
        let second = PCodeFloatingCardController()
        second.anchor = anchor
        var secondDismissed = 0
        second.onDismiss = { secondDismissed += 1 }
        second.update(content: AnyView(Text("Second").frame(width: 140, height: 50)))
        await drainMainQueue()
        #expect(!first.isOpen)
        #expect(firstDismissed == 1)
        #expect(second.isOpen)

        // File > Close (⌘W -> close:) closes the floating card rather than falling through.
        second.panelForTesting?.close(nil)
        #expect(!second.isOpen)
        #expect(secondDismissed == 1)
        // Forced teardown clears an in-flight animated exit immediately.
        second.close(animated: false, notify: false)
        #expect(second.panelForTesting?.parent == nil)
    }

    @MainActor
    @Test func fastReopenBumpsPresentationIDAndDismissActiveMatchesWindow() async {
        let (window, anchor) = makeHostWindow()
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 700, y: 100, width: 200, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            otherWindow.orderOut(nil)
        }
        let controller = PCodeFloatingCardController()
        controller.anchor = anchor
        controller.update(content: AnyView(Text("Card").frame(width: 120, height: 40)))
        await drainMainQueue()
        let firstID = controller.presentationIDForTesting
        #expect(firstID == 1)

        // dismissActive ignores unrelated windows and closes when the parent matches.
        #expect(!PCodeFloatingCardController.dismissActive(in: otherWindow))
        #expect(controller.isOpen)
        #expect(PCodeFloatingCardController.dismissActive(in: window))
        #expect(!controller.isOpen)

        // Reopening within the exit animation bumps presentationID so SwiftUI resets @State.
        controller.update(content: AnyView(Text("Card").frame(width: 120, height: 40)))
        await drainMainQueue()
        #expect(controller.isOpen)
        #expect(controller.presentationIDForTesting == firstID + 1)
        controller.close(animated: false, notify: false)
    }

    @MainActor
    @Test func mouseDownHandlesInsideAnchorOutsideAndPopUpMenu() async throws {
        let (window, anchor) = makeHostWindow()
        let menuWindow = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 120, height: 80),
            styleMask: [.borderless], backing: .buffered, defer: false)
        menuWindow.level = .popUpMenu
        defer {
            window.orderOut(nil)
            menuWindow.orderOut(nil)
        }
        let controller = PCodeFloatingCardController()
        controller.anchor = anchor
        var dismissed = 0
        controller.onDismiss = { dismissed += 1 }
        controller.update(content: AnyView(Text("Card").frame(width: 160, height: 60)))
        await drainMainQueue()
        let panel = try #require(controller.panelForTesting)

        func click(in target: NSWindow, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: target.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }

        // Click inside the card passes through without dismissing.
        let insideCenter = NSPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        #expect(controller.handleMouseDown(try click(in: panel, at: insideCenter)) != nil)
        #expect(controller.isOpen)

        // Click inside an NSMenu popup window does not dismiss the card.
        #expect(controller.handleMouseDown(try click(in: menuWindow, at: NSPoint(x: 20, y: 20))) != nil)
        #expect(controller.isOpen)

        // Click on the anchor closes the card and consumes the event (toggle semantics).
        let anchorPoint = anchor.convert(NSPoint(x: 10, y: 10), to: nil)
        #expect(controller.handleMouseDown(try click(in: window, at: anchorPoint)) == nil)
        #expect(!controller.isOpen)
        #expect(dismissed == 1)

        // Reopen and verify a click outside closes and passes the event through.
        controller.close(animated: false, notify: false)
        controller.update(content: AnyView(Text("Card").frame(width: 160, height: 60)))
        await drainMainQueue()
        #expect(controller.isOpen)
        let outsidePoint = NSPoint(x: 400, y: 350)
        #expect(controller.handleMouseDown(try click(in: window, at: outsidePoint)) != nil)
        #expect(!controller.isOpen)
        #expect(dismissed == 2)
        controller.close(animated: false, notify: false)
    }

    @Test func paletteEdgeCasesHandleEmptyPaletteAndCustomStyle() {
        let bareDark = PCodePickTheme.Base(
            background: PCodeRGB(red: 0.08, green: 0.09, blue: 0.10),
            foreground: PCodeRGB(red: 0.9, green: 0.9, blue: 0.9))
        let barePalette = PCodeCardPalette(base: bareDark, border: nil)
        #expect(barePalette.accent.contrast(with: barePalette.surface) >= PCodeCardPalette.minimumSecondaryContrast)
        #expect(barePalette.border != barePalette.surface)

        let customDim = PCodeRGB(red: 0.55, green: 0.60, blue: 0.65)
        let customAccent = PCodeRGB(red: 0.25, green: 0.75, blue: 0.85)
        let customSelected = PCodeRGB(red: 0.20, green: 0.55, blue: 0.75)
        let style = PCodePickStyle(accent: customAccent, selected: customSelected, dim: customDim)
        let styled = PCodeCardPalette(base: bareDark, border: nil, style: style)
        #expect(styled.secondary == customDim)
        #expect(styled.accent == customAccent)
        #expect(styled.selection == styled.surface.mixed(with: customSelected, 0.24))
    }
}
