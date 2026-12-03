import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

@Suite(.serialized)
struct PCodeMotionTests {
    @Test func exitsAreFasterThanEntersForTransientChrome() {
        #expect(PCodeMotion.overlayExitDuration < PCodeMotion.overlayEnterDuration)
        #expect(PCodeMotion.popoverExitDuration < PCodeMotion.popoverEnterDuration)
        #expect(PCodeMotion.toastExitDuration < PCodeMotion.toastEnterDuration)
        #expect(PCodeMotion.peekExitDuration < PCodeMotion.peekEnterDuration)
        #expect(PCodeMotion.peekExpandDuration >= PCodeMotion.peekEnterDuration)
    }

    @Test func reduceMotionDisablesOptionalMotionFactories() {
        #expect(PCodeMotion.micro(reduceMotion: false) != nil)
        #expect(PCodeMotion.micro(reduceMotion: true) == nil)

        #expect(PCodeMotion.disclosure(reduceMotion: false) != nil)
        #expect(PCodeMotion.disclosure(reduceMotion: true) == nil)

        #expect(PCodeMotion.scroll(reduceMotion: false) != nil)
        #expect(PCodeMotion.scroll(reduceMotion: true) == nil)

        #expect(PCodeMotion.panel(reduceMotion: false) != nil)
        #expect(PCodeMotion.panel(reduceMotion: true) == nil)

        #expect(PCodeMotion.popoverResize(reduceMotion: false) != nil)
        #expect(PCodeMotion.popoverResize(reduceMotion: true) == nil)

        #expect(PCodeMotion.selectionGlide(reduceMotion: false) != nil)
        #expect(PCodeMotion.selectionGlide(reduceMotion: true) == nil)

        #expect(PCodeMotion.promptQueue(reduceMotion: false) != nil)
        #expect(PCodeMotion.promptQueue(reduceMotion: true) == nil)

        #expect(PCodeMotion.listReorder(reduceMotion: false) != nil)
        #expect(PCodeMotion.listReorder(reduceMotion: true) == nil)

        #expect(PCodeMotion.pulse(reduceMotion: false) != nil)
        #expect(PCodeMotion.pulse(reduceMotion: true) == nil)
    }

    @Test func speedScaleScalesDurationsAndClampsNegativeValues() {
        let original = PCodeMotion.speedScale
        defer { PCodeMotion.speedScale = original }

        PCodeMotion.speedScale = 2.0
        #expect(abs(PCodeMotion.scaled(0.20) - 0.40) < 0.0001)

        PCodeMotion.speedScale = -1.0
        #expect(PCodeMotion.scaled(0.20) == 0)
    }

    @Test func peekRevealClipShapeInterpolatesFromCardToFullBounds() {
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let insets = EdgeInsets(top: 14, leading: 8, bottom: 14, trailing: 212)

        let startBounds = PCodePeekRevealClipShape(
            progress: 0, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(startBounds.minX - 8) < 0.01)
        #expect(abs(startBounds.minY - 14) < 0.01)
        #expect(abs(startBounds.width - 780) < 0.01)
        #expect(abs(startBounds.height - 672) < 0.01)

        let midBounds = PCodePeekRevealClipShape(
            progress: 0.5, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(midBounds.minX - 4) < 0.01)
        #expect(abs(midBounds.width - 890) < 0.01)

        let endBounds = PCodePeekRevealClipShape(
            progress: 1.0, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(endBounds.minX) < 0.01)
        #expect(abs(endBounds.minY) < 0.01)
        #expect(abs(endBounds.width - 1000) < 0.01)
        #expect(abs(endBounds.height - 700) < 0.01)
    }

    @Test func peekControllerPromotesMatchingLiveSessionAndExpands() {
        let controller = PCodePeekController()
        let paneID = UUID()
        let target = PCodePeekTarget(
            sessionID: "sess-live-1",
            title: "Live Session",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 4,
            updatedDate: nil,
            isOpen: true,
            paneID: paneID,
            info: nil
        )

        controller.peekFromMenu(target)
        #expect(controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)

        let promotion = controller.promoteToActive(paneID: paneID, sessionID: "sess-live-1", isTerminalPane: false)
        #expect(promotion != nil)
        #expect(promotion?.paneID == paneID)
        #expect(promotion?.sessionID == "sess-live-1")
        #expect(promotion?.wasLiveCard == true)
        #expect(promotion?.wasTerminalPane == false)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .expandIntoActive)
    }

    @Test func peekControllerPromotesMatchingSavedSession() {
        let controller = PCodePeekController()
        let target = PCodePeekTarget(
            sessionID: "sess-saved-42",
            title: "Saved Session",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 2,
            updatedDate: nil,
            isOpen: false,
            paneID: nil,
            info: nil
        )

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: nil, sessionID: "sess-saved-42", isTerminalPane: true)
        #expect(promotion != nil)
        #expect(promotion?.sessionID == "sess-saved-42")
        #expect(promotion?.wasLiveCard == false)
        // Saved sessions always peek in the floating card, even when terminal mode is active.
        #expect(promotion?.wasTerminalPane == false)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .expandIntoActive)
    }

    @MainActor @Test func stoppedPickerDisablesFieldAndIgnoresFocus() {
        let picker = PCodePicker()
        let field = PCodePickField()
        field.picker = picker
        picker.field = field
        #expect(!picker.isStopped)

        picker.stop()
        #expect(picker.isStopped)
        #expect(!field.isEnabled)
        #expect(!field.isSelectable)
        #expect(field.refusesFirstResponder)
        #expect(field.hitTest(NSPoint(x: 4, y: 4)) == nil)
    }

    @Test func peekControllerFadesOutInsteadOfExpandingWhenDifferentSessionSelected() {
        let controller = PCodePeekController()
        let peekedPane = UUID()
        let otherPane = UUID()
        let target = PCodePeekTarget(
            sessionID: "sess-a",
            title: "Session A",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: true,
            paneID: peekedPane,
            info: nil
        )

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: otherPane, sessionID: "sess-b")
        #expect(promotion == nil)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)
    }

    @Test func peekControllerNeverPromotesTaskPeekIntoScrollback() {
        let controller = PCodePeekController()
        let task = PCodeTask(
            id: "task-1",
            title: "Ship motion",
            ready: true
        )
        let target = PCodePeekTarget.task(task, projectPath: "/tmp/proj")
        #expect(!target.matches(paneID: UUID(), sessionID: "sess-1"))

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: UUID(), sessionID: "sess-1")
        #expect(promotion == nil)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)
    }
}
